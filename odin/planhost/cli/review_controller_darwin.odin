#+build darwin
package cli

import "core:mem"
import "core:sys/posix"
import fr "../../flowrun"
import process "../../../vendor/miko/process"

Review_Boundary :: #type proc(ctx: rawptr) -> fr.Status

Review_Reply :: struct {
	status:  fr.Status,
	verdict: fr.Review_Verdict,
	n:       int,
	bytes:   [fr.MAX_TEXT_BYTES]u8,
}

@(private)
Review_Context :: struct {
	check:  Review_Boundary,
	ctx:    rawptr,
	status: fr.Status,
}

@(private)
review_cancelled :: proc(p: rawptr) -> bool {
	c := (^Review_Context)(p)
	c.status = c.check(c.ctx)
	return c.status != .Ok
}

@(private)
Review_Scratch :: struct {
	request: [fr.REVIEW_REQUEST_BYTES]u8,
	reply:   [fr.REVIEW_REPLY_BYTES + 1]u8,
	exe:     [fr.MAX_PATH_BYTES + 1]u8,
	cwd:     [fr.MAX_WORKDIR_BYTES + 1]u8,
	home:    [fr.MAX_HOME_BYTES + 6]u8,
}

@(private)
review_work_identity :: proc(path: cstring) -> (device, inode: u64, ok: bool) {
	fd := posix.open(path, {.DIRECTORY, .CLOEXEC})
	if fd < 0 {
		return 0, 0, false
	}
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {
		return 0, 0, false
	}
	return u64(u32(st.st_dev)), u64(st.st_ino), true
}

review_controller :: proc(grant: fr.Grant, identity: fr.Review_Identity, input: string, check: Review_Boundary, ctx: rawptr, a: mem.Allocator) -> Review_Reply {
	g := grant
	if check == nil || !fr.grant_valid(&g) {
		return Review_Reply{status = .Failed}
	}
	s, err := new(Review_Scratch, a)
	if err != nil {
		return Review_Reply{status = .Out_Of_Memory}
	}
	defer {
		mem.zero_explicit(s, size_of(Review_Scratch))
		free(s, a)
	}
	n, ok := fr.review_encode_request(s.request[:], identity, transmute([]u8)input)
	if !ok {
		return Review_Reply{status = .Failed}
	}
	copy(s.exe[:], grant.executable)
	copy(s.cwd[:], grant.working_dir)
	copy(s.home[:], "HOME=")
	copy(s.home[5:], grant.home)
	cwd := cstring(raw_data(s.cwd[:]))
	device, inode, stat_ok := review_work_identity(cwd)
	if !stat_ok || device != identity.device || inode != identity.inode {
		return Review_Reply{status = .Failed}
	}

	argv := [2]cstring{cstring(raw_data(s.exe[:])), nil}
	env := [3]cstring{cstring(raw_data(s.home[:])), "PATH=/usr/bin:/bin", nil}
	spec := process.Launch_Spec{exe = argv[0], argv = raw_data(argv[:]), envp = raw_data(env[:]), cwd = cwd}
	c := Review_Context{check = check, ctx = ctx}
	child: process.Child
	launched := process.launch(&child, spec, review_cancelled, &c)
	if launched.stage == .Cancelled {
		return Review_Reply{status = c.status}
	}
	if launched.stage != .None {
		return Review_Reply{status = .Failed}
	}

	known := process.Exit_State.Running
	written, count := 0, 0
	eof := false
	failure := fr.Status.Ok
	for {
		failure = check(ctx)
		if failure != .Ok {
			break
		}
		info := process.inspect_exit(&child)
		known = info.state
		if known == .Lost || (known == .Exited && (!info.clean || written != n)) {
			failure = .Failed
			break
		}
		if eof && known == .Exited {
			break
		}

		progress := false
		if written < n {
			moved, status, _ := process.write_some(&child, s.request[written:n])
			if status == .Failed || status == .Broken_Pipe {
				failure = .Failed
				break
			}
			if status == .Progress {
				written += moved
				progress = true
				if written == n {
					process.close_stdin(&child)
				}
			}
		}
		if !eof {
			moved, status, _ := process.read_some(&child, s.reply[count:])
			if status == .Failed || status == .Broken_Pipe {
				failure = .Failed
				break
			}
			if status == .Progress {
				count += moved
				progress = true
				if count > fr.REVIEW_REPLY_BYTES {
					failure = .Failed
					break
				}
			}
			if status == .Eof {
				eof = true
				progress = true
				process.close_stdout(&child)
			}
		}
		if !progress && process.wait_ready(&child, written < n, !eof, 20).failed {
			failure = .Failed
			break
		}
	}

	cleaned := process.shutdown(&child, known, process.Policy{grace_ms = 100, reap_ms = 1000}, {})
	boundary := check(ctx)
	if failure != .Ok {
		return Review_Reply{status = failure}
	}
	if boundary != .Ok {
		return Review_Reply{status = boundary}
	}
	if !cleaned.reaped || !cleaned.clean || cleaned.overrun || cleaned.lost || cleaned.reap_failed {
		return Review_Reply{status = .Failed}
	}
	verdict, payload, valid := fr.review_decode_reply(s.reply[:count], identity)
	if !valid {
		return Review_Reply{status = .Failed}
	}
	result := Review_Reply{status = .Ok, verdict = verdict, n = len(payload)}
	copy(result.bytes[:], payload)
	boundary = check(ctx)
	if boundary != .Ok {
		return Review_Reply{status = boundary}
	}
	return result
}
