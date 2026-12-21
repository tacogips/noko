#+build darwin
package memorycli

import memory "../memory"
import store "../memory/store"
import "core:c"
import "core:mem"
import "core:sys/posix"

// Process streams are borrowed through run and never closed by it.
Streams :: struct {
	in_fd:  i32,
	out_fd: i32,
	err_fd: i32,
}

ROOT_HELP :: `Usage: noko memory <command> [options]
Versioned durable memory in a private store directory.
Each scope is its own namespace. Values are opaque bytes up to 65536.
Commands
  get      noko memory get --store DIR --scope S --key K [--version V]
  put      noko memory put --store DIR --scope S --key K --expected N --delivery D
  update   noko memory update --store DIR --scope S --key K --expected N --delivery D
  delete   noko memory delete --store DIR --scope S --key K --expected N --delivery D
  history  noko memory history --store DIR --scope S --key K [--before V] [--limit N]
  diff     noko memory diff --store DIR --scope S --key K --from V --to V
Put and update read the value from stdin. Names match [A-Za-z0-9_-]{1,128}.
Use --help after a command for its notes.
`

GET_HELP :: `Usage: noko memory get --store DIR --scope S --key K [--version V]
Write the exact live bytes of the head or of version V. No newline is added.
A missing key, a missing version and a deleted revision exit 1.
`

PUT_HELP :: `Usage: noko memory put --store DIR --scope S --key K --expected N --delivery D < VALUE
Create or recreate a key from stdin. N is the current version, 0 for a new key.
Only put may initialize the store. Prints version, parent, state and digest.
`

UPDATE_HELP :: `Usage: noko memory update --store DIR --scope S --key K --expected N --delivery D < VALUE
Replace a live value from stdin. N must be the current version.
An unchanged value still appends one version.
`

DELETE_HELP :: `Usage: noko memory delete --store DIR --scope S --key K --expected N --delivery D
Append a tombstone to a live key. N must be the current version.
`

HISTORY_HELP :: `Usage: noko memory history --store DIR --scope S --key K [--before V] [--limit N]
Print revisions newest first, strictly below V. N is 1 to 100 and defaults to 32.
Each row is version, parent, state and digest separated by tabs.
`

DIFF_HELP :: `Usage: noko memory diff --store DIR --scope S --key K --from V --to V
Print both revisions in argument order then same or changed.
`

USAGE_ERROR :: "noko: error: invalid memory arguments, see noko memory --help\n"
WRITE_ERROR :: "noko: error: writing the result failed\n"

@(rodata)
VERB_HELP := [Command]string {
	.Get     = GET_HELP,
	.Put     = PUT_HELP,
	.Update  = UPDATE_HELP,
	.Delete  = DELETE_HELP,
	.History = HISTORY_HELP,
	.Diff    = DIFF_HELP,
}

diagnostic :: proc(e: store.Error) -> string {
	switch e {
	case .None:
		return ""
	case .Not_Found:
		return "noko: error: memory key or version not found\n"
	case .Conflict:
		return "noko: error: memory write conflict\n"
	case .Invalid:
		return "noko: error: memory input or store directory is invalid\n"
	case .Resource:
		return "noko: error: memory resource limit reached\n"
	case .Busy:
		return "noko: error: memory store is locked\n"
	case .Io:
		return "noko: error: memory store io failed\n"
	case .Corrupt:
		return "noko: error: memory store data is invalid\n"
	}
	return "noko: error: memory store io failed\n"
}

// Write all bytes, retrying interrupted and short writes.
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	retries := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 {
			if posix.errno() == .EINTR && retries < 16 {
				retries += 1
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		done += int(n)
	}
	return true
}

// Read up to len(dst) bytes, returning how many arrived before end of input.
read_bounded :: proc(fd: i32, dst: []u8) -> (n: int, ok: bool) {
	retries := 0
	for n < len(dst) {
		room: int = len(dst) - n
		got := posix.read(posix.FD(fd), raw_data(dst[n:]), c.size_t(room))
		if got < 0 {
			if posix.errno() == .EINTR && retries < 16 {
				retries += 1
				continue
			}
			return n, false
		}
		if got == 0 {
			break
		}
		n += int(got)
	}
	return n, true
}

// A bounded output buffer sized for the largest page of rows.
Out :: struct {
	buf: [16384]u8,
	n:   int,
}

out_str :: proc(o: ^Out, s: string) {
	n := copy(o.buf[o.n:], s)
	o.n += n
}

out_u64 :: proc(o: ^Out, v: u64) {
	tmp: [20]u8
	i := len(tmp)
	x := v
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	n := copy(o.buf[o.n:], tmp[i:])
	o.n += n
}

out_row :: proc(o: ^Out, r: memory.Revision) {
	out_u64(o, r.version)
	out_str(o, "\t")
	out_u64(o, r.parent)
	out_str(o, "\t")
	if r.state == .Live {
		out_str(o, "live\t")
		hex := memory.hex_of(r.digest)
		out_str(o, string(hex[:]))
	} else {
		out_str(o, "deleted\t-")
	}
	out_str(o, "\n")
}

finish_out :: proc(o: ^Out, s: Streams) -> int {
	if !write_all(s.out_fd, o.buf[:o.n]) {
		_ = write_all(s.err_fd, transmute([]u8)string(WRITE_ERROR))
		return 1
	}
	return 0
}

fail :: proc(s: Streams, e: store.Error) -> int {
	_ = write_all(s.err_fd, transmute([]u8)diagnostic(e))
	return 1
}

// Run one memory command. Exit 0 on success, 2 for usage and 1 otherwise.
run :: proc(args: []string, s: Streams, allocator := context.allocator) -> int {
	req, usage := parse(args)
	switch usage {
	case .Bad:
		_ = write_all(s.err_fd, transmute([]u8)string(USAGE_ERROR))
		return 2
	case .Help_Root:
		if !write_all(s.out_fd, transmute([]u8)string(ROOT_HELP)) {
			_ = write_all(s.err_fd, transmute([]u8)string(WRITE_ERROR))
			return 1
		}
		return 0
	case .Help_Verb:
		if !write_all(s.out_fd, transmute([]u8)VERB_HELP[req.cmd]) {
			_ = write_all(s.err_fd, transmute([]u8)string(WRITE_ERROR))
			return 1
		}
		return 0
	case .None:
	}

	out: Out
	switch req.cmd {
	case .Put, .Update, .Delete:
		value: []u8
		buf: []u8
		defer delete(buf, allocator)
		if takes_value(req.cmd) {
			// One probe byte past the bound detects overflow.
			aerr: mem.Allocator_Error
			buf, aerr = make([]u8, memory.MAX_VALUE + 1, allocator)
			if aerr != nil {
				return fail(s, .Resource)
			}
			n, ok := read_bounded(s.in_fd, buf)
			if !ok {
				return fail(s, .Io)
			}
			if n > memory.MAX_VALUE {
				return fail(s, .Invalid)
			}
			value = buf[:n]
		}
		verb := memory.Verb.Put
		#partial switch req.cmd {
		case .Update:
			verb = .Update
		case .Delete:
			verb = .Delete
		}
		rev, _, err := store.mutate(req.store, memory.Request{scope = req.scope, key = req.key, delivery = req.delivery, verb = verb, expected = req.expected}, value)
		if err != .None {
			return fail(s, err)
		}
		out_row(&out, rev)
		return finish_out(&out, s)
	case .Get:
		value, err := store.get(req.store, req.scope, req.key, req.version, allocator)
		if err != .None {
			return fail(s, err)
		}
		defer store.destroy_bytes(value, allocator)
		if !write_all(s.out_fd, value) {
			_ = write_all(s.err_fd, transmute([]u8)string(WRITE_ERROR))
			return 1
		}
		return 0
	case .History:
		rows, err := store.history(req.store, req.scope, req.key, req.before, req.limit, allocator)
		if err != .None {
			return fail(s, err)
		}
		defer store.destroy_rows(rows, allocator)
		for r in rows {
			out_row(&out, r)
		}
		return finish_out(&out, s)
	case .Diff:
		a, b, same, err := store.diff(req.store, req.scope, req.key, req.from, req.to)
		if err != .None {
			return fail(s, err)
		}
		out_row(&out, a)
		out_row(&out, b)
		out_str(&out, "same\n" if same else "changed\n")
		return finish_out(&out, s)
	}
	return fail(s, .Io)
}
