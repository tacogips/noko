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
  restore  noko memory restore --store DIR --scope S --id I --expected E --delivery D
  snapshot      noko memory snapshot --store DIR --scope S --id I
  snapshot      noko memory snapshot (capture | list | inspect) --store DIR --scope S [options]
  snapshot-get  noko memory snapshot-get --store DIR --scope S --id I --key K
  pin      noko memory pin --store DIR --scope S --id I
  unpin    noko memory unpin --store DIR --scope S --id I
  stage    noko memory stage --store DIR --scope S --id A
  release  noko memory release --store DIR --scope S --id A
  rebuild  noko memory rebuild --store DIR
  query    noko memory query --store DIR --scope S --limit N [--after K]
  gc       noko memory gc --store DIR (--dry-run | --apply TOKEN) --limit N [--after HEX]
Put, update and stage read the value from stdin. Names match [A-Za-z0-9_-]{1,128}.
Use --help after a command for its notes.
`

SNAPSHOT_HELP :: `Usage: noko memory snapshot --store DIR --scope S --id I
       noko memory snapshot capture --store DIR --scope S --id I --expected E --delivery D --expires-at T
       noko memory snapshot list --store DIR --scope S [--after I] [--limit N]
       noko memory snapshot inspect --store DIR --scope S --id I
The first form binds I permanently to a sorted manifest of every head in scope S,
deleted keys included. It prints the key count and the seal. The same capture again
prints the same seal. A changed capture under the same ID exits 1. Read it with
snapshot-get. It never frees any bytes.
The sub-commands pin the heads of one scope until an expiry. E is the scope epoch,
read it with list. T is absolute UTC Unix seconds, above now and at most 30 days
ahead. Capture, list and inspect never change the epoch or any value.
The two kinds of snapshot are separate. The same ID may name one of each.
Values are never printed. Use --help after a sub-command for its notes.
`

CAPTURE_HELP :: `Usage: noko memory snapshot capture --store DIR --scope S --id I --expected E --delivery D --expires-at T
Record every head of the scope including tombstones, as references to revisions.
E must equal the current epoch. A repeated DELIVERY returns the first answer.
Prints id, captured epoch, expiry, entry count and manifest SHA-256 separated by tabs.
At most 1024 keys, 16 MiB live bytes, 64 active snapshots and 64 MiB pinned per scope.
`

LIST_HELP :: `Usage: noko memory snapshot list --store DIR --scope S [--after I] [--limit N]
Print "epoch E" then the active snapshots in binary ID order after I.
N is 1 to 100 and defaults to 32. Expired snapshots are hidden.
`

INSPECT_HELP :: `Usage: noko memory snapshot inspect --store DIR --scope S --id I
Print the header then one row per key with key, source version, state and digest.
A missing, expired or other scope snapshot exits 1.
`

RESTORE_HELP :: `Usage: noko memory restore --store DIR --scope S --id I --expected E --delivery D
Append ordinary revisions so each key again holds the captured live bytes.
History is never rolled back. E must equal the current epoch, not the captured one.
A repeated DELIVERY returns the first answer and changes nothing.
Prints id, expected epoch, committed epoch and the number of changed keys.
`

SNAPSHOT_GET_HELP :: `Usage: noko memory snapshot-get --store DIR --scope S --id I --key K
Write the exact verified live bytes of K as captured. No newline is added.
An unknown snapshot, a missing key and a deleted key exit 1.
`

PIN_HELP :: `Usage: noko memory pin --store DIR --scope S --id I
Set the durable pin of an existing snapshot. Prints nothing. Repeating it succeeds.
`

UNPIN_HELP :: `Usage: noko memory unpin --store DIR --scope S --id I
Clear the durable pin of an existing snapshot. Prints nothing. Repeating it succeeds.
An unpin never releases snapshot bytes, a snapshot member stays protected.
`

STAGE_HELP :: `Usage: noko memory stage --store DIR --scope S --id A < VALUE
Publish the bytes from stdin and an active root for A in one commit. Prints the digest.
The same bytes again succeed. Other bytes under A exit 1.
`

RELEASE_HELP :: `Usage: noko memory release --store DIR --scope S --id A
End the active root of A. The ID stays reserved. Prints nothing. Repeating it succeeds.
The bytes remain until an explicit gc --apply proves them unreachable.
`

REBUILD_HELP :: `Usage: noko memory rebuild --store DIR
Verify every revision then replace the query projection and its watermark atomically.
Prints the watermark digest.
`

QUERY_HELP :: `Usage: noko memory query --store DIR --scope S --limit N [--after K]
Print live keys of S in binary order after K as key, version and digest separated by tabs.
N is 1 to 100. Reads only. An absent, stale or damaged index exits 1, run rebuild.
`

GC_HELP :: `Usage: noko memory gc --store DIR --dry-run --limit N [--after HEX]
       noko memory gc --store DIR --apply TOKEN --limit N [--after HEX]
Scan at most N blob rows after HEX in digest order. A dry run opens read-only and prints
candidate digests then a summary of last digest, candidates, bytes checked and token.
Apply deletes exactly the candidates of that plan after replanning under the writer lock.
Any drift exits 1 and nothing is deleted. Age is never used.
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
	.Get              = GET_HELP,
	.Put              = PUT_HELP,
	.Update           = UPDATE_HELP,
	.Delete           = DELETE_HELP,
	.History          = HISTORY_HELP,
	.Diff             = DIFF_HELP,
	.Restore          = RESTORE_HELP,
	.Snapshot         = SNAPSHOT_HELP,
	.Snapshot_Capture = CAPTURE_HELP,
	.Snapshot_List    = LIST_HELP,
	.Snapshot_Inspect = INSPECT_HELP,
	.Snapshot_Get     = SNAPSHOT_GET_HELP,
	.Pin              = PIN_HELP,
	.Unpin            = UNPIN_HELP,
	.Stage            = STAGE_HELP,
	.Release          = RELEASE_HELP,
	.Rebuild          = REBUILD_HELP,
	.Query            = QUERY_HELP,
	.Gc               = GC_HELP,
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
	case .Stale:
		return "noko: error: memory query index is absent or stale, run noko memory rebuild\n"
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

// A bounded output buffer sized for the largest result. Every result is
// complete before the first byte is written.
Out :: struct {
	buf: []u8,
	n:   int,
}

SNAPSHOT_OUT :: 1 << 18
// Holds the longest page of every other verb, 100 query rows with long keys.
PAGE_OUT :: 1 << 15

out_str :: proc(o: ^Out, s: string) {
	n := copy(o.buf[o.n:], s)
	o.n += n
}

out_hex :: proc(o: ^Out, d: memory.Digest) {
	hex := memory.hex_of(d)
	out_str(o, string(hex[:]))
}

out_header :: proc(o: ^Out, h: ^store.Header) {
	out_str(o, store.header_id(h))
	out_str(o, "\t")
	out_u64(o, h.epoch)
	out_str(o, "\t")
	out_u64(o, h.expires)
	out_str(o, "\t")
	out_u64(o, h.count)
	out_str(o, "\t")
	hex := memory.hex_of(h.manifest)
	out_str(o, string(hex[:]))
	out_str(o, "\n")
}

out_member :: proc(o: ^Out, e: ^memory.Entry) {
	out_str(o, memory.entry_key(e))
	out_str(o, "\t")
	out_u64(o, e.version)
	out_str(o, "\t")
	if e.state == .Live {
		out_str(o, "live\t")
		hex := memory.hex_of(e.digest)
		out_str(o, string(hex[:]))
	} else {
		out_str(o, "deleted\t-")
	}
	out_str(o, "\n")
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
	obuf, oerr := make([]u8, SNAPSHOT_OUT if req.cmd == .Snapshot_Inspect || req.cmd == .Snapshot_List else PAGE_OUT, allocator)
	if oerr != nil {
		return fail(s, .Resource)
	}
	defer delete(obuf, allocator)
	out.buf = obuf
	switch req.cmd {
	case .Snapshot_Capture, .Snapshot_List, .Snapshot_Inspect, .Restore:
		return run_snapshot(req, &out, s, allocator)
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
	case .Snapshot:
		count, seal, _, err := store.snapshot(req.store, req.scope, req.id)
		if err != .None {
			return fail(s, err)
		}
		out_u64(&out, count)
		out_str(&out, "\t")
		out_hex(&out, seal)
		out_str(&out, "\n")
		return finish_out(&out, s)
	case .Snapshot_Get:
		value, err := store.snapshot_get(req.store, req.scope, req.id, req.key, allocator)
		if err != .None {
			return fail(s, err)
		}
		defer store.destroy_bytes(value, allocator)
		if !write_all(s.out_fd, value) {
			_ = write_all(s.err_fd, transmute([]u8)string(WRITE_ERROR))
			return 1
		}
		return 0
	case .Pin, .Unpin:
		err := store.set_pin(req.store, req.scope, req.id, req.cmd == .Pin)
		if err != .None {
			return fail(s, err)
		}
		return 0
	case .Stage:
		buf, aerr := make([]u8, memory.MAX_VALUE + 1, allocator)
		if aerr != nil {
			return fail(s, .Resource)
		}
		defer delete(buf, allocator)
		n, ok := read_bounded(s.in_fd, buf)
		if !ok {
			return fail(s, .Io)
		}
		if n > memory.MAX_VALUE {
			return fail(s, .Invalid)
		}
		digest, err := store.stage(req.store, req.scope, req.id, buf[:n])
		if err != .None {
			return fail(s, err)
		}
		out_hex(&out, digest)
		out_str(&out, "\n")
		return finish_out(&out, s)
	case .Release:
		err := store.release(req.store, req.scope, req.id)
		if err != .None {
			return fail(s, err)
		}
		return 0
	case .Rebuild:
		mark, err := store.rebuild(req.store)
		if err != .None {
			return fail(s, err)
		}
		out_hex(&out, mark.digest)
		out_str(&out, "\n")
		return finish_out(&out, s)
	case .Query:
		rows, err := store.query(req.store, req.scope, req.after, req.limit, allocator)
		if err != .None {
			return fail(s, err)
		}
		defer store.destroy_keys(rows, allocator)
		for _, i in rows {
			out_str(&out, store.key_of(&rows[i]))
			out_str(&out, "\t")
			out_u64(&out, rows[i].version)
			out_str(&out, "\t")
			out_hex(&out, rows[i].digest)
			out_str(&out, "\n")
		}
		return finish_out(&out, s)
	case .Gc:
		plan: store.Gc_Plan
		err: store.Error
		if req.apply {
			plan, err = store.gc_apply(req.store, req.token, req.cursor, req.has_cursor, req.limit, allocator)
		} else {
			plan, err = store.gc_dry_run(req.store, req.cursor, req.has_cursor, req.limit, allocator)
		}
		if err != .None {
			return fail(s, err)
		}
		defer store.destroy_plan(plan, allocator)
		for d in plan.candidates {
			out_hex(&out, d)
			out_str(&out, "\n")
		}
		if plan.scanned == 0 {
			out_str(&out, "-")
		} else {
			out_hex(&out, plan.last)
		}
		out_str(&out, "\t")
		out_u64(&out, u64(len(plan.candidates)))
		out_str(&out, "\t")
		out_u64(&out, plan.checked)
		out_str(&out, "\t")
		out_hex(&out, plan.token)
		out_str(&out, "\n")
		return finish_out(&out, s)
	}
	return fail(s, .Io)
}
