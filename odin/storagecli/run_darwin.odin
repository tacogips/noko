#+build darwin
package storagecli

// Host execution of `noko storage`. See docs/migration/noko-storage-soko.md.
//
// Phase one runs before any child exists. It reads the grant, checks the directory
// identity, reads the bounded body, admits the request and checks the cursor and the
// sibling. A denial here starts nothing. Phase two starts the fixed sibling, forwards the
// grant and the request and then sends the single start frame. That is the only point
// where the worker may touch storage. One loop owns start, revocation, timeout and
// cancellation, so they cannot interleave. A stopped attempt stays stopped.
//
// Exit 0 is a validated success. Exit 1 is any failure and exit 2 is a usage error.

import "core:c"
import "core:sys/posix"
import "core:time"
import storage "../storage"

// Process streams are borrowed through run and never closed by it.
Streams :: struct {
	in_fd:  i32,
	out_fd: i32,
	err_fd: i32,
}

HANDSHAKE :: 10 * time.Second
// The worker refuses longer grants, so the host does too.
GRANT_LIFETIME_MAX :: 10 * time.Minute
GRANT_FRAME_MAX :: 4096
ERR_MAX :: 64
CHUNK :: 16384

S_IFMT :: u32(0o170000)
S_IFIFO :: u32(0o010000)
S_IFSOCK :: u32(0o140000)
PRIVATE_MODE :: u32(0o077)

write_text :: proc(fd: i32, text: string) -> bool {
	return write_all(fd, transmute([]u8)text)
}

// Run one storage command. Exit 0 on success, 2 for usage and 1 otherwise.
run :: proc(args: []string, s: Streams, allocator := context.allocator) -> int {
	// Local SQLite maintenance has no grant and starts no worker.
	if len(args) > 0 && args[0] == COMPACT_VERB {
		return run_compact(args[1:], s, allocator)
	}
	a, usage := parse(args)
	switch usage {
	case .Bad:
		_ = write_text(s.err_fd, USAGE_ERROR)
		return 2
	case .Help_Root:
		return help_out(s, ROOT_HELP, "")
	case .Help_Verb:
		return help_out(s, verb_help(a.verb), COMMON_HELP)
	case .None:
	}
	context.allocator = allocator
	if !signals_install() {
		return report(s, Failure{.Unavailable, .Ok})
	}
	defer signals_restore()
	f := operate(a, s)
	if f.status == .Ok {
		return 0
	}
	return report(s, f)
}

@(private)
help_out :: proc(s: Streams, first: string, second: string) -> int {
	if !write_text(s.out_fd, first) || !write_text(s.out_fd, second) {
		_ = write_text(s.err_fd, WRITE_ERROR)
		return 1
	}
	return 0
}

@(private)
report :: proc(s: Streams, f: Failure) -> int {
	o: Out
	defer out_destroy(&o)
	render_failure(&o, f)
	if !o.bad {
		_ = write_all(s.err_fd, o.buf[:])
	}
	return 1
}

// The grant channel is a pipe or socket. A regular file or terminal cannot be revoked.
channel_ok :: proc(fd: posix.FD) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return false
	}
	kind := u32(transmute(posix._mode_t)st.st_mode) & S_IFMT
	return kind == S_IFIFO || kind == S_IFSOCK
}

// The inherited directory must be the private directory the grant names. The device
// is widened from 32 bits exactly as the worker does.
dir_matches :: proc(fd: posix.FD, gf: storage.Grant_Frame) -> bool {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.geteuid() {
		return false
	}
	if u32(transmute(posix._mode_t)st.st_mode) & PRIVATE_MODE != 0 {
		return false
	}
	return u64(u32(st.st_dev)) == gf.dir_dev && u64(st.st_ino) == gf.dir_ino
}

// Reads the one bounded grant frame. A closed channel before the header is a revocation.
read_grant_frame :: proc(fd: posix.FD, d: Deadline) -> (frame: []u8, st: storage.Status) {
	header: [storage.FRAME_HEADER]u8
	switch io := read_exact(fd, header[:], d); io {
	case .Ok:
	case .Eof:
		return nil, .Cancelled
	case .Timeout, .Cancelled, .Failed:
		return nil, io_status(io)
	}
	n, ok := storage.frame_body_length(header[:])
	if !ok || n > GRANT_FRAME_MAX {
		return nil, .Protocol
	}
	buf, err := make([]u8, storage.FRAME_HEADER + n)
	if err != nil {
		return nil, .Unavailable
	}
	copy(buf, header[:])
	if io := read_exact(fd, buf[storage.FRAME_HEADER:], d); io != .Ok {
		delete(buf)
		return nil, io_status(io)
	}
	return buf, .Ok
}

// Reads the put body to its end. One byte beyond the ceiling is read as a probe and
// refused, so an oversized body fails before any child exists. The caller owns the
// returned array, which is empty on every failure.
@(private)
read_body :: proc(fd: posix.FD, caller: Channel, ceiling: int, d: Deadline) -> (body: [dynamic]u8, st: storage.Status) {
	buf: [dynamic]u8
	chunk: [CHUNK]u8
	for {
		if stop_requested() {
			delete(buf)
			return nil, .Cancelled
		}
		left := left_ms(d)
		if left <= 0 {
			delete(buf)
			return nil, .Timeout
		}
		if !channel_quiet(caller, d) {
			delete(buf)
			return nil, closed_reason(d)
		}
		p := Pollfd {
			fd     = c.int(fd),
			events = POLLIN,
		}
		if poll_fds([]Pollfd{p}, min(left, POLL_STEP_MS)) <= 0 {
			continue
		}
		room := min(ceiling + 1 - len(buf), len(chunk))
		k, eof, failed := read_some(fd, chunk[:room])
		if failed {
			delete(buf)
			return nil, .Unavailable
		}
		if k > 0 {
			if _, err := append(&buf, ..chunk[:k]); err != nil {
				delete(buf)
				return nil, .Unavailable
			}
			if len(buf) > ceiling {
				delete(buf)
				return nil, .Limit
			}
		}
		if eof {
			return buf, .Ok
		}
	}
}

// The late gate. A result that arrives after revocation, expiry or cancellation is dropped.
authority_lost :: proc(d: Deadline, caller: Channel) -> storage.Status {
	if stop_requested() {
		return .Cancelled
	}
	if left_ms(d) <= 0 {
		return .Timeout
	}
	if !channel_quiet(caller, d) {
		return closed_reason(d)
	}
	return .Ok
}

// Phase one. Returns .Ok in the status after the output was written.
@(private)
operate :: proc(a: Args, s: Streams) -> Failure {
	caller := Channel{fd = posix.FD(a.grant_fd)}
	if !channel_ok(caller.fd) {
		return Failure{.Invalid_Input, .Ok}
	}
	frame, fst := read_grant_frame(caller.fd, deadline_after(HANDSHAKE))
	if fst != .Ok {
		return Failure{fst, .Ok}
	}
	defer delete(frame)
	gf, gerr := storage.decode_grant(frame)
	if gerr != .None || gf.deadline_ns > u64(max(i64)) {
		return Failure{.Protocol, .Ok}
	}
	left := time.Duration(i64(gf.deadline_ns) - time.to_unix_nanoseconds(time.now()))
	if left <= 0 {
		return Failure{.Timeout, .Ok}
	}
	if left > GRANT_LIFETIME_MAX {
		return Failure{.Protocol, .Ok}
	}
	dl := deadline_after(left)
	if !dir_matches(posix.FD(a.dir_fd), gf) {
		return Failure{.Denied, .Ok}
	}

	req := storage.Request {
		bucket     = a.bucket,
		name       = a.name,
		verb       = a.verb,
		limit      = a.limit,
		owner      = a.owner,
		generation = a.generation,
	}
	// Admit before reading the body so a denied request never consumes stdin.
	if d := storage.admit(gf.grant, req); d != .Allow {
		return Failure{storage.status_for(d), .Ok}
	}
	// The put body is owned until the exchange ends; body is its used part.
	owned: [dynamic]u8
	defer delete(owned)
	body: []u8
	if a.verb == .Put {
		got, bst := read_body(posix.FD(s.in_fd), caller, storage.content_cap(gf.grant), dl)
		if bst != .Ok {
			return Failure{bst, .Ok}
		}
		owned = got
		body = owned[:]
		req.length = len(body)
		if d := storage.admit(gf.grant, req); d != .Allow {
			return Failure{storage.status_for(d), .Ok}
		}
	}
	rf := storage.Request_Frame {
		attempt = a.attempt,
		req     = req,
		cursor  = a.cursor,
		payload = body,
	}
	streams := s
	path: Path
	return execute(&path, posix.FD(a.dir_fd), frame, gf, rf, dl, caller, stream_sink(&streams))
}

// The checked reply and its slices borrow the exchange until write returns.
Reply_Sink :: struct {
	user: rawptr,
	write: proc(user: rawptr, verb: storage.Verb, rep: storage.Reply, dl: Deadline) -> Failure,
}

@(private = "file")
stream_sink :: proc(streams: ^Streams) -> Reply_Sink {
	return {user = streams, write = proc(user: rawptr, verb: storage.Verb, rep: storage.Reply, dl: Deadline) -> Failure {
		return emit((cast(^Streams)user)^, verb, rep, dl)
	}}
}

// The mount owns the grant channel probe and latches its result. Check it
// before spawning, starting and publishing, and throughout the exchange.
Lifetime :: struct {
	user: rawptr,
	check: proc(user: rawptr) -> storage.Status,
}

exchange_authority :: proc(dl: Deadline, caller: Channel, lifetime: Lifetime) -> storage.Status {
	if lifetime.check == nil {
		return authority_lost(dl, caller)
	}
	if st := lifetime.check(lifetime.user); st != .Ok {
		return st
	}
	return .Timeout if left_ms(dl) == 0 else .Ok
}

// Borrows the checked launch descriptors, grant frame and request through the sink.
execute :: proc(
	path: ^Path, dir: posix.FD, frame: []u8, gf: storage.Grant_Frame,
	rf: storage.Request_Frame, dl: Deadline, caller: Channel, sink: Reply_Sink,
	lifetime := Lifetime{},
) -> Failure {
	if d := storage.admit(gf.grant, rf.req); d != .Allow {
		return Failure{storage.status_for(d), .Ok}
	}
	if len(rf.cursor) != 0 {
		if _, ok := storage.cursor_open(binding_for(gf, rf.req), rf.cursor); !ok {
			return Failure{.Invalid_Input, .Ok}
		}
	}
	request := storage.encode_request(rf)
	if request == nil {
		return Failure{.Invalid_Input, .Ok}
	}
	defer delete(request)
	start := storage.encode_start(storage.Start_Frame{attempt = rf.attempt, go = true})
	if start == nil {
		return Failure{.Protocol, .Ok}
	}
	defer delete(start)

	if (path.text[0] == 0 && !sibling_path(path)) || !sibling_checked(path_cstring(path)) {
		return Failure{.Unavailable, .Ok}
	}
	if st := exchange_authority(dl, caller, lifetime); st != .Ok {
		return Failure{st, .Ok}
	}
	ch, ok := spawn_worker(path_cstring(path), dir)
	if !ok {
		return Failure{.Unavailable, .Ok}
	}
	return exchange_reply(&ch, frame, request, start, gf, rf, dl, caller, sink, lifetime)
}

// Phase two. Owns the child until it is joined and output is written.
@(private)
exchange :: proc(
	ch: ^Child,
	grant_frame: []u8,
	request: []u8,
	start: []u8,
	gf: storage.Grant_Frame,
	rf: storage.Request_Frame,
	dl: Deadline,
	caller: Channel,
	s: Streams,
) -> Failure {
	streams := s
	return exchange_reply(ch, grant_frame, request, start, gf, rf, dl, caller, stream_sink(&streams), {})
}

@(private = "file")
exchange_reply :: proc(
	ch: ^Child, grant_frame, request, start: []u8, gf: storage.Grant_Frame,
	rf: storage.Request_Frame, dl: Deadline, caller: Channel, sink: Reply_Sink, lifetime: Lifetime,
) -> Failure {
	defer {
		_ = child_kill_reap(ch)
		child_close(ch)
	}
	verb := rf.req.verb
	// The start frame may reach a mutating worker from this flag on.
	started := false
	// Bytes of it that were accepted. Only the whole frame tells a worker to start.
	start_written := 0
	why := storage.Status.Ok
	reply: [dynamic]u8
	defer delete(reply)
	slug: [ERR_MAX]u8
	slug_n := 0
	slug_over := false
	out_eof := false
	err_eof := false
	sent := 0
	in_open := true
	chunk: [CHUNK]u8

	// The grant frame is small and the pipe is empty, so one write delivers it.
	if n, failed := write_some(ch.chan_fd, grant_frame); failed || n != len(grant_frame) {
		why = .Unavailable
	}
	for why == .Ok && !(out_eof && err_eof) {
		why = exchange_authority(dl, caller, lifetime)
		if why != .Ok {
			break
		}
		left := left_ms(dl)
		// The single start decision, after the request is delivered and authority was just seen live.
		if in_open && sent == len(request) {
			closed := close_fd(&ch.in_fd)
			in_open = false
			if !closed && lifetime.check != nil {
				why = .Cleanup_Failed
				break
			}
			started = true
			n, failed := write_some(ch.chan_fd, start)
			start_written = n
			if failed || n != len(start) {
				why = .Unavailable
				break
			}
		}
		fds: [4]Pollfd
		count := 0
		fds[count] = Pollfd {
			fd     = c.int(caller.fd),
			events = POLLIN,
		}
		count += 1
		at_out, at_err, at_in := -1, -1, -1
		if !out_eof {
			at_out = count
			fds[count] = Pollfd {
				fd     = c.int(ch.out_fd),
				events = POLLIN,
			}
			count += 1
		}
		if !err_eof {
			at_err = count
			fds[count] = Pollfd {
				fd     = c.int(ch.err_fd),
				events = POLLIN,
			}
			count += 1
		}
		if in_open {
			at_in = count
			fds[count] = Pollfd {
				fd     = c.int(ch.in_fd),
				events = POLLOUT,
			}
			count += 1
		}
		_ = poll_fds(fds[:count], min(left, POLL_STEP_MS))
		if at_out >= 0 && fds[at_out].revents != 0 {
			k, eof, failed := read_some(ch.out_fd, chunk[:])
			if failed {
				why = .Unavailable
				break
			}
			out_eof = eof
			if len(reply) + k > storage.FRAME_HEADER + storage.FRAME_MAX {
				why = .Protocol
				break
			}
			if k > 0 {
				if _, err := append(&reply, ..chunk[:k]); err != nil {
					why = .Unavailable
					break
				}
			}
		}
		if at_err >= 0 && fds[at_err].revents != 0 {
			k, eof, failed := read_some(ch.err_fd, chunk[:])
			if failed {
				why = .Unavailable
				break
			}
			err_eof = eof
			for i in 0 ..< k {
				if slug_n < len(slug) {
					slug[slug_n] = chunk[i]
					slug_n += 1
				} else {
					slug_over = true
				}
			}
		}
		if at_in >= 0 && fds[at_in].revents != 0 {
			end := min(len(request), sent + CHUNK)
			k, failed := write_some(ch.in_fd, request[sent:end])
			if failed {
				// The worker stopped reading. No start is sent. Its exit explains why.
				closed := close_fd(&ch.in_fd)
				in_open = false
				if !closed && lifetime.check != nil {
					why = .Cleanup_Failed
				}
			} else {
				sent += k
			}
		}
	}
	if why != .Ok {
		if why == .Cleanup_Failed {
			return settle(ch, Failure{.Cleanup_Failed, .Unavailable}, true)
		}
		return settle(ch, lost(verb, started, why), lifetime.check != nil)
	}

	// Both pipes ended, so the worker is exiting. Reap it before trusting anything.
	state: Reap
	wait_status: c.int
	if lifetime.check == nil {
		state, wait_status = child_wait(ch, STOP_GRACE)
	} else {
		drain := deadline_after(STOP_GRACE)
		for {
			if st := exchange_authority(dl, caller, lifetime); st != .Ok {
				return settle(ch, lost(verb, started, st), true)
			}
			left := min(left_ms(drain), left_ms(dl), POLL_STEP_MS)
			state, wait_status = child_wait(ch, time.Duration(left)*time.Millisecond)
			if state != .Running || left == 0 {
				break
			}
		}
		if state == .Lost {
			return Failure{.Cleanup_Failed, lost(verb, started, .Unavailable).status}
		}
	}
	if state != .Exited {
		return settle(ch, lost(verb, started, .Unavailable), lifetime.check != nil)
	}
	if lifetime.check != nil && !child_close(ch) {
		return Failure{.Cleanup_Failed, lost(verb, started, .Unavailable).status}
	}
	if late := exchange_authority(dl, caller, lifetime); late != .Ok {
		return settle(ch, lost(verb, started, late), lifetime.check != nil)
	}

	if len(reply) == 0 {
		// A known slug and a plain failure exit say which failure. It is bound to no
		// request, so after start it cannot say whether a mutation ran.
		if st, ok := slug_status(slug[:slug_n]); ok && !slug_over && exited_with(wait_status, 1) {
			if st == .Cleanup_Failed || st == .Unknown_Mutation {
				if lifetime.check != nil {
					return Failure{st, .Unavailable}
				}
			} else {
				return lost(verb, started, st)
			}
		}
		return lost(verb, started, .Unavailable)
	}
	expect := storage.Expect {
		attempt    = rf.attempt,
		generation = rf.req.generation,
		verb       = verb,
		target     = rf.req.name,
	}
	rep, derr := storage.decode_reply(reply[:], expect)
	if derr != .None {
		// Only a malformed frame is the worker's fault.
		return lost(verb, started, derr == .No_Memory ? .Unavailable : .Protocol)
	}
	defer storage.reply_destroy(&rep)
	if rep.status != .Ok {
		if !exited_with(wait_status, 1) {
			return lost(verb, started, .Protocol)
		}
		return Failure{rep.status, rep.cause}
	}
	// A success is a sent start, a clean exit, a silent stderr and a reply that matches
	// the request.
	if !success_ok(start_written, len(start), exited_with(wait_status, 0), slug_n == 0, reply_ok(gf, rf, rep)) {
		return lost(verb, started, .Protocol)
	}
	return sink.write(sink.user, verb, rep, dl)
}

// Joins the child and wraps a failed join around the primary failure.
@(private)
settle :: proc(ch: ^Child, f: Failure, check_close := false) -> Failure {
	stopped := child_stop(ch, check_close)
	if stopped || f.status == .Cleanup_Failed {
		return f
	}
	return Failure{.Cleanup_Failed, f.status}
}

// Writes the validated result under what is left of the grant. Get writes the exact
// bytes and nothing else.
@(private)
emit :: proc(s: Streams, verb: storage.Verb, rep: storage.Reply, dl: Deadline) -> Failure {
	// A finished mutation whose result cannot be written is reported as unknown so the
	// caller reconciles by head or get.
	if verb == .Get {
		if io := deliver(posix.FD(s.out_fd), rep.data, dl, true); io != .Ok {
			return lost(verb, true, io_status(io))
		}
		return Failure{}
	}
	o: Out
	defer out_destroy(&o)
	render_reply(&o, verb, rep)
	if o.bad {
		return lost(verb, true, .Unavailable)
	}
	if io := deliver(posix.FD(s.out_fd), o.buf[:], dl, true); io != .Ok {
		return lost(verb, true, io_status(io))
	}
	return Failure{}
}
