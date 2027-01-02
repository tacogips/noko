#+build darwin
package memoryrecordcli

import "core:c"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import memorycli "../memorycli"
import mr "../memoryrecords"
import store "../memoryrecords/store"

PAYLOAD_FILE_ERROR :: "noko: error: reading payload file failed\n"
ARGUMENT_ERROR :: "noko: error: invalid memory record arguments\n"
OUTPUT_ERROR :: "noko: error: writing the result failed\n"
COMMITTED_ERROR :: "noko: error: writing the result failed after the change was committed\n"

@(private, rodata)
VERB_HELP := [mr.Verb]string {
	.Save        = "Usage: noko memory save ID [--memory-root DIR] --workflow-id W (--payload-json JSON | --payload-file FILE) [--node-id N] [--tag T] [--related-id R] [--file F]\n",
	.Load        = "Usage: noko memory load ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N] [--max-payload-bytes N] [--match TEXT] [--tag T] [--related-id R]\n",
	.Update      = "Usage: noko memory update ID [--memory-root DIR] --workflow-id W --record-id R (--payload-json JSON | --payload-file FILE) [--tag T] [--related-id R] [--file F | --clear-files]\n",
	.Search      = "Usage: noko memory search ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N] [--max-payload-bytes N] [--match TEXT] [--tag T] [--related-id R]\n",
	.Tags        = "Usage: noko memory tags ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N]\n",
	.Related_Ids = "Usage: noko memory related-ids ID [--memory-root DIR] --workflow-id W [--record-id R] [--limit N]\n",
	.Metadata    = "Usage: noko memory metadata ID [--memory-root DIR]\n",
	.History         = "Usage: noko memory history ID [--memory-root DIR] --record-id R [--before-version B] [--limit L] [--output json]\n",
	.Show_Version    = "Usage: noko memory show-version ID [--memory-root DIR] --record-id R --version V [--output json]\n",
	.Restore_Version = "Usage: noko memory restore-version ID [--memory-root DIR] --record-id R --version V --expected-head-version H [--output json]\n",
	.Undo            = "Usage: noko memory undo ID [--memory-root DIR] --record-id R --expected-head-version H [--output json]\n",
	.Redo            = "Usage: noko memory redo ID [--memory-root DIR] --record-id R --expected-head-version H [--output json]\n",
	.Retire_History  = "Usage: noko memory retire-history ID --memory-root DIR --record-id R --workflow-id W --node-id N --tag T --expected-head-version H --through-version K [--dry-run]\n",
}

@(private)
diagnostic :: proc(e: store.Error) -> string {
	switch e {
	case .None:
		return ""
	case .Invalid:
		return "noko: error: memory record input is invalid\n"
	case .Not_Found:
		return "noko: error: memory record or database not found\n"
	case .Unsafe:
		return "noko: error: memory record path is not private\n"
	case .Foreign:
		return "noko: error: memory record database is incompatible\n"
	case .Owner:
		return "noko: error: memory record is owned elsewhere\n"
	case .Link:
		return "noko: error: related memory record does not resolve\n"
	case .Exhausted:
		return "noko: error: memory record counter is exhausted\n"
	case .Limit:
		return "noko: error: memory record limit exceeded\n"
	case .Resource:
		return "noko: error: memory record resource limit reached\n"
	case .Busy:
		return "noko: error: memory record database is locked\n"
	case .Io:
		return "noko: error: memory record database io failed\n"
	case .Corrupt:
		return "noko: error: memory record data is invalid\n"
	case .Conflict:
		return "noko: error: history head version conflict\n"
	case .Scope:
		return "noko: error: retirement scope does not match record\n"
	}
	return "noko: error: memory record database io failed\n"
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done, retries := 0, 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR && retries < 16 {
			retries += 1
			continue
		}
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	return true
}

@(private)
say :: proc(fd: i32, text: string) -> bool {
	return write_all(fd, transmute([]u8)text)
}

// Refuse a command that neither grammar owns, with the raw diagnostic.
reject :: proc(err_fd: i32) -> int {
	_ = say(err_fd, memorycli.USAGE_ERROR)
	return 2
}

// The whole of one bounded regular file. Links, devices and pipes refuse.
@(private)
read_payload_file :: proc(path: string, a: mem.Allocator) -> (text: string, ok: bool) {
	cpath, cerr := strings.clone_to_cstring(path, a)
	if cerr != nil {
		return "", false
	}
	fd := posix.open(cpath, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {
		return "", false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || u32(transmute(posix._mode_t)st.st_mode) & 0o170000 != 0o100000 ||
	   st.st_size < 0 || i64(st.st_size) > mr.MAX_JSON_BYTES {
		return "", false
	}
	// One spare byte detects a file that grew past the bound.
	buf, aerr := make([]u8, mr.MAX_JSON_BYTES + 1, a)
	if aerr != nil {
		return "", false
	}
	done := 0
	for done < len(buf) {
		remaining: int = len(buf) - done
		n := posix.read(fd, raw_data(buf[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n < 0 {
			return "", false
		}
		if n == 0 {
			break
		}
		done += int(n)
	}
	if done > mr.MAX_JSON_BYTES {
		return "", false
	}
	return string(buf[:done]), true
}

// Run one record command without an ambient root.
run :: proc(args: []string, out_fd, err_fd: i32) -> int {
	return run_with_home(args, "", out_fd, err_fd)
}

// Run one record command. home locates the ambient root and is used only when
// the request names none. Exit 0 on success, 2 for usage and 1 otherwise.
run_with_home :: proc(args: []string, home: string, out_fd, err_fd: i32) -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		_ = say(err_fd, diagnostic(.Resource))
		return 1
	}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)
	cmd, meta, usage := parse_request(args, true, scratch)
	switch usage {
	case .Bad:
		_ = say(err_fd, ARGUMENT_ERROR)
		return 2
	case .Help:
		if !say(out_fd, VERB_HELP[cmd.verb]) {
			_ = say(err_fd, OUTPUT_ERROR)
			return 1
		}
		return 0
	case .Incomplete:
		_ = say(err_fd, "noko: error: retire-history requires an absolute --memory-root, --record-id, --workflow-id, --node-id, --tag, --expected-head-version and --through-version\n")
		return 1
	case .Range:
		_ = say(err_fd, "noko: error: history limit must be from 1 through 1000\n")
		return 1
	case .None:
	}
	if meta.payload_file != "" {
		text, read := read_payload_file(meta.payload_file, scratch)
		if !read {
			_ = say(err_fd, PAYLOAD_FILE_ERROR)
			return 1
		}
		canonical, cerr := mr.canonicalize(text, scratch)
		switch cerr {
		case .None:
			cmd.payload = canonical
		case .Invalid:
			_ = say(err_fd, ARGUMENT_ERROR)
			return 2
		case .Resource:
			_ = say(err_fd, diagnostic(.Resource))
			return 1
		}
	}
	out: []u8
	err: store.Error
	if meta.has_explicit_root {
		out, err = store.execute(&cmd)
	} else {
		out, err = store.execute_ambient(&cmd, home)
	}
	if err != .None {
		_ = say(err_fd, diagnostic(err))
		return 1
	}
	defer store.destroy_output(out)
	if !write_all(out_fd, out) {
		committed := false
		#partial switch cmd.verb {
		case .Save, .Update, .Restore_Version, .Undo, .Redo:
			committed = true
		case .Retire_History:
			committed = !cmd.dry_run
		}
		_ = say(err_fd, COMMITTED_ERROR if committed else OUTPUT_ERROR)
		return 1
	}
	return 0
}
