package link

import "core:c"
import "core:mem"
import px "core:sys/posix"

foreign import libc "system:System"
@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "proc_pidpath")
	pid_path :: proc(pid: px.pid_t, out: rawptr, size: u32) -> c.int ---
	@(private, link_name = "getpeereid")
	peer_eid :: proc(fd: px.FD, uid: ^px.uid_t, gid: ^px.gid_t) -> c.int ---
	@(private, link_name = "proc_listpids")
	list_pids :: proc(kind, group: u32, out: rawptr, size: c.int) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_init")
	actions_init :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_destroy")
	actions_destroy :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_adddup2")
	actions_dup :: proc(a: ^rawptr, fd, target: px.FD) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addopen")
	actions_open :: proc(a: ^rawptr, fd: px.FD, path: cstring, flags: c.int, mode: px.mode_t) -> c.int ---
	@(private, link_name = "posix_spawn_file_actions_addfchdir_np")
	actions_chdir :: proc(a: ^rawptr, fd: px.FD) -> c.int ---
	@(private, link_name = "posix_spawnattr_init")
	attr_init :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_destroy")
	attr_destroy :: proc(a: ^rawptr) -> c.int ---
	@(private, link_name = "posix_spawnattr_setflags")
	attr_flags :: proc(a: ^rawptr, flags: c.short) -> c.int ---
	@(private, link_name = "posix_spawnattr_setpgroup")
	attr_group :: proc(a: ^rawptr, group: px.pid_t) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigmask")
	attr_mask :: proc(a: ^rawptr, mask: ^px.sigset_t) -> c.int ---
	@(private, link_name = "posix_spawnattr_setsigdefault")
	attr_default :: proc(a: ^rawptr, mask: ^px.sigset_t) -> c.int ---
}

STEP_MS :: u64(8000)
EXPIRY_TAIL_MS :: u64(4000)
MAX_LIFETIME_MS :: u64(86_401_000)
RECORD_FD :: px.FD(9)
PROJECTION_FD :: px.FD(12)
@(private) MAX_RECORD :: 8192

now_ms :: proc() -> (u64, Error) {
	t: px.timespec
	if px.clock_gettime(.MONOTONIC, &t) != {} || t.tv_sec < 0 || t.tv_nsec < 0 ||
	   t.tv_nsec >= 1_000_000_000 || u64(t.tv_sec) > (max(u64)-999)/1000 {
		return 0, .Timeout
	}
	return u64(t.tv_sec)*1000 + u64(t.tv_nsec)/1_000_000, .None
}

ordinary_end :: proc(start, limit: u64) -> (u64, Error) {
	if start >= limit || start > max(u64)-STEP_MS do return 0, .Timeout
	return min(start+STEP_MS, limit), .None
}

@(private)
verify_open_image :: proc(image: ^Image, executable: bool, size: u64, end: u64) -> (px.FD, Error) {
	fd, st, err := walk(path_text(&image.path), false, end)
	if err != .None do return -1, err
	if executable && st.st_size > 1<<30 {
		return -1, first_error(.Size, close_fd(&fd))
	}
	err = check_image(fd, st, image, executable, size, end)
	if err != .None {
		return -1, first_error(err, close_fd(&fd))
	}
	return fd, .None
}

@(private)
verify_image :: proc(image: ^Image, executable: bool, size, end: u64) -> Error {
	fd, err := verify_open_image(image, executable, size, end)
	if err != .None do return err
	return close_fd(&fd)
}

@(private)
running_image :: proc(pid: px.pid_t, image: ^Image, end: u64) -> Error {
	path: Path
	if pid_path(pid, raw_data(path[:]), u32(len(path))) <= 0 || path[MAX_PATH-1] != 0 ||
	   path_text(&path) != path_text(&image.path) {
		return .Path
	}
	return verify_image(image, true, 0, end)
}

// Read the sealed identity for start selection. The caller still owns fd 9.
launch_identity :: proc() -> (Identity, Error) {
	p, err := read_launch()
	return p.projection.id, err
}

launch_info :: proc(plan: ^Plan) -> (Identity, bool, Path, Pin, Error) {
	private_route, err := plan_route(plan)
	if err != .None || !identity_valid(plan.projection.id) do return {}, false, {}, {}, first_error(err, .Record)
	return plan.projection.id, private_route, plan.projection.root.path, plan.projection.root.pin, .None
}

@(private)
read_launch :: proc() -> (Plan, Error) {
	now, err := now_ms()
	if err != .None do return {}, err
	end, limit_err := ordinary_end(now, max(u64))
	if limit_err != .None do return {}, limit_err
	buf: [MAX_RECORD]u8
	raw, record_err := read_record(RECORD_FD, buf[:], end)
	if record_err != .None do return {}, record_err
	return decode_plan(raw)
}

// The caller owns fd 9, the decoded ITF bytes and validation of the
// inventory/row schema. A successful Plan is single-use.
bind :: proc(path: string, bytes: []u8, lane: Lane, schema: Schema, start: Start, rows: u32) -> (Plan, Error) {
	now, err := now_ms()
	if err != .None do return {}, err
	end, limit_err := ordinary_end(now, max(u64))
	if limit_err != .None do return {}, limit_err
	p, plan_err := read_launch()
	if plan_err != .None do return {}, plan_err
	proj := &p.projection
	if proj.id.lane != lane || proj.id.schema != schema || proj.id.start != start || proj.id.rows != rows ||
	   path != path_text(&p.trace.path) || len(bytes) == 0 || u64(len(bytes)) != p.trace_size ||
	   (lane == .Custody && len(bytes) > 16*1024*1024) || digest(bytes) != proj.id.trace {
		return {}, .Identity
	}
	end = min(end, proj.end-STEP_MS)
	if px.fcntl(RECORD_FD, .SETFD, c.int(1)) < 0 do return {}, .Record
	if err = running_image(px.getpid(), &p.runner, end); err != .None do return {}, err
	if err = verify_root(&proj.root, end); err != .None do return {}, err
	if err = verify_image(&p.trace, false, p.trace_size, end); err != .None do return {}, err
	return p, .None
}

Poll_Hook :: proc(data: rawptr, events: px.Poll_Event, end: u64) -> Error
Parent_Fds :: struct {
	// Zero denotes absent. The caller owns all supplied descriptors.
	approval: [6]px.FD,
	stdout, stderr, peer: px.FD,
	// Nil requests read readiness. Empty interests omit the socket for this poll.
	interests: proc(data: rawptr) -> px.Poll_Event,
	service: Poll_Hook,
	service_data: rawptr,
}

Phase :: enum {Fresh, Ready, Compare, Reply, Closing, Failed, Done}
Evidence :: struct {
	first: Error,
	cleanup: bit_set[Error; u64],
	cleanup_count: u32,
	cleanup_events: [32]Error,
	closed_frame, eof, reaped, forced, uncertain: bool,
	status: c.int,
	pid: px.pid_t,
}

@(private)
Channel :: struct {
	input, output: px.FD,
	buf: []u8,
	allocator: mem.Allocator,
	phase: Phase,
	id: Identity,
	index: u32,
	request: Digest,
	action: u8,
	op: u16,
	end, step, wait_budget: u64,
	extended: bool,
	evidence: Evidence,
}

// A live Client or Server has a single synchronous owner and must stay in place.
Client :: struct {
	wire: Channel,
	plan: Plan,
	image: px.FD,
	pid: px.pid_t,
	parent: Parent_Fds,
	parent_armed: bool,
	projection_consumed: bool,
	projection_sha: Digest,
	waits: [dynamic][2]u64,
}

Server :: struct {
	wire: Channel,
	p: Projection,
	projection_sha: Digest,
}

client_evidence :: proc(client: ^Client) -> Evidence { return client.wire.evidence }
server_evidence :: proc(server: ^Server) -> Evidence { return server.wire.evidence }
server_identity :: proc(server: ^Server) -> Identity { return server.wire.id }
client_projection_digest :: proc(client: ^Client) -> Digest { return client.projection_sha }
server_projection_digest :: proc(server: ^Server) -> Digest { return server.projection_sha }
server_deadline :: proc(server: ^Server) -> u64 { return server.wire.step }
server_worker :: proc(server: ^Server) -> (Path, Pin, Digest, Error) {
	ch := &server.wire
	w := &server.p.worker
	if ch.phase != .Reply || w^ == (Image{}) do return {}, {}, {}, failed(ch, .State)
	if err := verify_image(w, true, 0, ch.step); err != .None do return {}, {}, {}, failed(ch, err)
	return w.path, w.pin, w.sha, .None
}

@(private)
failed :: proc(ch: ^Channel, err: Error) -> Error {
	if ch.phase == .Fresh || ch.phase == .Done do return err
	ch.phase = .Failed
	if ch.evidence.first == .Invalid do ch.evidence.first = err
	cleanup(ch, close_fd(&ch.output))
	return err
}

@(private)
cleanup :: proc(ch: ^Channel, err: Error) {
	if err == .None do return
	ch.evidence.cleanup += {err}
	if ch.evidence.cleanup_count < len(ch.evidence.cleanup_events) {
		ch.evidence.cleanup_events[ch.evidence.cleanup_count] = err
	}
	ch.evidence.cleanup_count += 1
}

@(private)
alloc_wire :: proc(ch: ^Channel, p: ^Projection, allocator: mem.Allocator) -> Error {
	buf, err := make([]u8, MAX_FRAME, allocator)
	if err != nil do return failed(ch, .Allocate)
	ch.buf = buf
	ch.allocator = allocator
	ch.id = p.id
	ch.end = p.end
	ch.wait_budget = p.wait_budget
	return .None
}

@(private)
close_wire :: proc(ch: ^Channel) {
	cleanup(ch, close_fd(&ch.output))
	cleanup(ch, close_fd(&ch.input))
	if ch.buf != nil {
		delete(ch.buf, ch.allocator)
		ch.buf = nil
	}
}

@(private)
wire_setup :: proc(fd: px.FD, writer: bool) -> bool {
	st: px.stat_t
	flags := px.fcntl(fd, .GETFL)
	return flags >= 0 && flags & 3 == (1 if writer else 0) &&
	       px.fstat(fd, &st) == {} && px.S_ISFIFO(st.st_mode) &&
	       px.fcntl(fd, .SETFD, c.int(1)) >= 0 &&
	       px.fcntl(fd, .SETFL, flags | px.O_NONBLOCK) >= 0 &&
	       (!writer || px.fcntl(fd, px.FCNTL_Cmd(73), c.int(1)) >= 0)
}

@(private)
poll_io :: proc(fd: px.FD, want: px.Poll_Event, end: u64, parent: ^Parent_Fds) -> Error {
	fds := [2]px.pollfd{{fd = fd, events = want}, {}}
	for {
		count: px.nfds_t = 1
		if parent != nil && parent.service != nil {
			interests := px.Poll_Event{.IN}
			if parent.interests != nil do interests = parent.interests(parent.service_data)
			if interests != {} {
				fds[1] = {fd = parent.peer, events = interests}
				count = 2
			}
		}
		ms, err := remaining(end)
		if err != .None {
			return err
		}
		n := px.poll(raw_data(fds[:]), count, ms)
		if n < 0 {
			if px.errno() == .EINTR do continue
			return .Read
		}
		if _, time_err := remaining(end); time_err != .None {
			return time_err
		}
		if n == 0 do continue
		if count == 2 && fds[1].revents != {} {
			if .NVAL in fds[1].revents {
				return .Parent
			}
			if service_err := parent.service(parent.service_data, fds[1].revents, end); service_err != .None {
				return service_err
			}
			if _, time_err := remaining(end); time_err != .None {
				return time_err
			}
		}
		if .NVAL in fds[0].revents {
			return .Read
		}
		if fds[0].revents != {} {
			return .None
		}
	}
}

@(private)
quiet :: proc(fd: px.FD, end: u64) -> Error {
	item := [1]px.pollfd{{fd = fd, events = {.IN}}}
	for {
		if _, err := remaining(end); err != .None {
			return err
		}
		n := px.poll(raw_data(item[:]), 1, 0)
		if n < 0 && px.errno() == .EINTR do continue
		if _, err := remaining(end); err != .None {
			return err
		}
		if n < 0 || .NVAL in item[0].revents || .ERR in item[0].revents {
			return .Read
		}
		if .IN in item[0].revents {
			return .Trailing
		}
		if .HUP in item[0].revents {
			return .EOF
		}
		return .None
	}
}

@(private)
wire_read :: proc(fd: px.FD, dest: []u8, end: u64, parent: ^Parent_Fds = nil) -> (int, Error) {
	for {
		if err := poll_io(fd, {.IN}, end, parent); err != .None {
			return 0, err
		}
		n := px.read(fd, raw_data(dest), len(dest))
		if n < 0 && (px.errno() == .EINTR || px.errno() == .EAGAIN) do continue
		if _, err := remaining(end); err != .None {
			return 0, err
		}
		if n < 0 {
			return 0, .Read
		}
		return int(n), .None
	}
}

@(private)
read_full :: proc(fd: px.FD, dest: []u8, end: u64, parent: ^Parent_Fds) -> Error {
	for at := 0; at < len(dest); {
		n, err := wire_read(fd, dest[at:], end, parent)
		if err != .None {
			return err
		}
		if n == 0 {
			return .EOF
		}
		at += n
	}
	return .None
}

@(private)
receive :: proc(ch: ^Channel, kind: Kind, parent: ^Parent_Fds = nil) -> (Frame, Error) {
	if err := read_full(ch.input, ch.buf[:HEADER_SIZE], ch.step, parent); err != .None do return {}, err
	n, err := header_size(ch.buf[:HEADER_SIZE], ch.id, kind, ch.index)
	if err != .None do return {}, err
	end := HEADER_SIZE+n+len(Digest{})
	if err = read_full(ch.input, ch.buf[HEADER_SIZE:end], ch.step, parent); err != .None do return {}, err
	frame, frame_err := decode_frame(ch.buf[:end], ch.id, kind, ch.index)
	if frame_err != .None do return {}, frame_err
	if _, err = remaining(ch.step); err != .None do return {}, err
	return frame, .None
}

@(private)
send :: proc(ch: ^Channel, kind: Kind, body: []u8, parent: ^Parent_Fds = nil) -> (Digest, Error) {
	packet, err := encode_frame(ch.buf, ch.id, kind, ch.index, body)
	if err != .None do return {}, err
	for at := 0; at < len(packet); {
		if err = poll_io(ch.output, {.OUT}, ch.step, parent); err != .None {
			return {}, err
		}
		n := px.write(ch.output, raw_data(packet[at:]), uint(len(packet))-uint(at))
		if n < 0 && (px.errno() == .EINTR || px.errno() == .EAGAIN) do continue
		if _, err = remaining(ch.step); err != .None {
			return {}, err
		}
		if n <= 0 {
			return {}, .Write
		}
		at += int(n)
	}
	c := Cursor{data = packet[len(packet)-len(Digest{}):]}
	return get_digest(&c), .None
}

@(private)
eof :: proc(ch: ^Channel) -> Error {
	probe: [1]u8
	n, err := wire_read(ch.input, probe[:], ch.step)
	if err != .None do return err
	if n != 0 do return .Trailing
	ch.evidence.eof = true
	return close_fd(&ch.input)
}

@(private)
set_step :: proc(ch: ^Channel, caller_end: u64) -> Error {
	now, err := now_ms()
	if err != .None do return err
	ch.extended = false
	ch.step, err = ordinary_end(now, min(caller_end, ch.end-STEP_MS))
	return err
}

// Only a lane that independently established the live, predeclared wait may
// call this. It owns the ticket/generation comparison and once-per-job ledger.
@(private)
extend :: proc(ch: ^Channel, before, after, lifetime, original: u64) -> Error {
	end, err := expiry_end(before, after, lifetime, original, ch.end-STEP_MS)
	if err != .None || ch.extended || end <= ch.step || lifetime+EXPIRY_TAIL_MS > ch.wait_budget {
		return .Timeout
	}
	now, clock_err := now_ms()
	if clock_err != .None || now >= ch.step || now >= original || after > now do return .Timeout
	ch.extended = true
	ch.step = end
	ch.wait_budget -= lifetime+EXPIRY_TAIL_MS
	return .None
}

Wait_Window :: struct { before, after, lifetime, original, generation: u64 }

@(private)
peek_child :: proc(client: ^Client, end: u64) -> (bool, Error) {
	for {
		if _, err := remaining(end); err != .None {
			return false, err
		}
		info: px.siginfo_t
		if px.waitid(.P_PID, px.id_t(client.pid), &info, {.EXITED, .NOHANG, .NOWAIT}) == 0 {
			if info.si_pid == 0 {
				return false, .None
			}
			if info.si_pid == client.pid {
				return true, .None
			}
		} else if px.errno() == .EINTR {
			continue
		}
		client.wire.evidence.uncertain = true
		return false, .Wait
	}
}

@(private)
group_has_other :: proc(pid: px.pid_t) -> bool {
	members: [16]px.pid_t
	px.errno(.NONE)
	n := list_pids(2, u32(pid), raw_data(members[:]), size_of(members))
	if n < 0 || n >= size_of(members) || n % size_of(px.pid_t) != 0 ||
	   (n == 0 && px.errno() != .NONE) {
		return true
	}
	for member in members[:int(n)/size_of(px.pid_t)] {
		if member != 0 && member != pid {
			return true
		}
	}
	return false
}

@(private)
wait_child :: proc(client: ^Client, end: u64, contain: bool) -> Error {
	ch := &client.wire
	if client.pid <= 1 || ch.evidence.reaped || ch.evidence.uncertain do return .Wait
	for {
		ms, err := remaining(end)
		if err != .None {
			return err
		}
		ready, peek_err := peek_child(client, end)
		if peek_err != .None {
			return peek_err
		}
		if ready {
			if group_has_other(client.pid) {
				if !contain {
					return .Group
				}
				cleanup(ch, .Group)
				ch.evidence.forced = true
				if px.getpgid(client.pid) != client.pid ||
				   (px.killpg(client.pid, .SIGKILL) != {} && px.errno() != .ESRCH) {
					cleanup(ch, .Group)
				}
			}
			status: c.int
			got := px.waitpid(client.pid, &status, {.NOHANG})
			if got < 0 && px.errno() == .EINTR do continue
			if got != client.pid {
				ch.evidence.uncertain = true
				return .Wait
			}
			ch.evidence.status = status
			ch.evidence.reaped = true
			_, err = remaining(end)
			return err
		}
		if px.poll(nil, 0, min(ms, 5)) < 0 && px.errno() != .EINTR {
			return .Wait
		}
	}
}

@(private)
launch :: proc(client: ^Client, in_fd, out_fd: px.FD, end: u64) -> Error {
	p := &client.plan.projection
	a, attr: rawptr
	if actions_init(&a) != 0 do return .Spawn
	err := Error.Spawn
	if attr_init(&attr) == 0 {
		err = launch_actions(client, &a, &attr, in_fd, out_fd, p, end)
		if attr_destroy(&attr) != 0 do cleanup(&client.wire, .Spawn)
	}
	if actions_destroy(&a) != 0 do cleanup(&client.wire, .Spawn)
	return err
}

@(private)
no_sigpipe :: proc(fd: px.FD) -> px.result {
	on: c.int = 1
	return px.setsockopt(fd, px.SOL_SOCKET, px.Sock_Option(0x1022), &on, size_of(on))
}

@(private)
approval_layout :: proc(parent: ^Parent_Fds, root: Pin) -> bool {
	if parent.service == nil || parent.peer < 3 ||
	   (parent.approval[4] == 0) != (parent.approval[5] == 0) {
		return false
	}
	used: [11]px.FD
	reserved := [?]px.FD{RECORD_FD, PROJECTION_FD, parent.stdout, parent.stderr, parent.peer}
	copy(used[:], reserved[:])
	for fd in used[:4] {
		if fd == parent.peer do return false
	}
	for fd, i in parent.approval {
		if i >= 4 && fd == 0 do continue
		for previous in used[:5+i] {
			if fd == previous do return false
		}
		used[5+i] = fd
		st: px.stat_t
		if fd < 3 || px.fstat(fd, &st) != {} {
			return false
		}
		if i == 2 {
			if !px.S_ISSOCK(st.st_mode) {
				return false
			}
		} else if !px.S_ISDIR(st.st_mode) || !private_mode(st) ||
		          transmute(u16)st.st_mode & 0o777 != 0o700 || (i == 3 && native_pin(st) != root) {
			return false
		}
	}
	sockets := [2]px.FD{parent.peer, parent.approval[2]}
	for fd in sockets {
		st: px.stat_t
		flags := px.fcntl(fd, .GETFL)
		peer_pid: px.pid_t
		peer_len: px.socklen_t = size_of(peer_pid)
		uid: px.uid_t
		gid: px.gid_t
		if px.getsockopt(fd, 0, px.Sock_Option(2), &peer_pid, &peer_len) != {} ||
		   peer_len != size_of(peer_pid) || peer_pid != px.getpid() ||
		   peer_eid(fd, &uid, &gid) != 0 || uid != px.getuid() {
			return false
		}
		if px.fstat(fd, &st) != {} || !px.S_ISSOCK(st.st_mode) || flags < 0 ||
		   px.fcntl(fd, .SETFL, flags | px.O_NONBLOCK) < 0 ||
		   no_sigpipe(fd) != {} {
			return false
		}
	}
	return true
}

@(private)
launch_actions :: proc(client: ^Client, a, attr: ^rawptr, in_fd, out_fd: px.FD, p: ^Projection, end: u64) -> Error {
	layout := [12]px.FD{-1, client.parent.stdout, client.parent.stderr, -1, -1, -1, -1, -1, -1,
	                    PROJECTION_FD, in_fd, out_fd}
	if p.id.lane == .Approval {
		for fd, i in client.parent.approval {
			if fd != 0 do layout[i+3] = fd
		}
	}
	if client.parent.stdout < 3 || client.parent.stderr < 3 do return .Path
	logs: [2]px.stat_t
	for i in 0..<2 {
		fd := layout[i+1]
		flags := px.fcntl(fd, .GETFL)
		if flags < 0 || flags & 3 != 1 || flags & px.O_APPEND == 0 ||
		   px.fstat(fd, &logs[i]) != {} || !private_mode(logs[i]) ||
		   native_pin(logs[i]).mode != 0o100600 || logs[i].st_nlink != 1 {
			return .Path
		}
	}
	if native_pin(logs[0]) == native_pin(logs[1]) do return .Path
	lifted: [12]px.FD
	for &fd in lifted do fd = -1
	defer for &fd in lifted do cleanup(&client.wire, close_fd(&fd))
	if actions_open(a, 0, "/dev/null", 0, {}) != 0 do return .Spawn
	root_fd, root_stat, root_err := walk(path_text(&p.root.path), true, end)
	if root_err != .None do return root_err
	defer cleanup(&client.wire, close_fd(&root_fd))
	cwd := px.FD(px.fcntl(root_fd, .DUPFD_CLOEXEC, c.int(16)))
	if cwd < 0 do return .Spawn
	defer cleanup(&client.wire, close_fd(&cwd))
	if native_pin(root_stat) != p.root.pin || !private_mode(root_stat) || actions_chdir(a, cwd) != 0 {
		return .Path
	}
	for fd, target in layout {
		if fd < 0 do continue
		lifted[target] = px.FD(px.fcntl(fd, .DUPFD_CLOEXEC, c.int(16)))
		if lifted[target] < 0 || actions_dup(a, lifted[target], px.FD(target)) != 0 {
			return .Spawn
		}
	}
	mask, reset: px.sigset_t
	if px.sigemptyset(&mask) != 0 || px.sigfillset(&reset) != 0 ||
	   px.sigdelset(&reset, .SIGKILL) != 0 || px.sigdelset(&reset, .SIGSTOP) != 0 ||
	   attr_mask(attr, &mask) != 0 || attr_default(attr, &reset) != 0 ||
	   attr_group(attr, 0) != 0 || attr_flags(attr, 0x4000 | 0x80 | 0x04 | 0x08 | 0x02) != 0 {
		return .Spawn
	}
	path := cstring(raw_data(p.sibling.path[:]))
	argv := [3]cstring{path, nil, nil}
	if p.id.lane == .Approval {
		argv[1] = "-tests:deskproof_session"
	}
	env: [9]cstring
	storage: [8][MAX_PATH+32]u8
	root := path_text(&p.root.path)
	keys := [?]string{"HOME=", "TMPDIR=", "TMP=", "TEMP=", "XDG_CONFIG_HOME=", "XDG_DATA_HOME=", "XDG_STATE_HOME=", "XDG_CACHE_HOME="}
	leaves := [?]string{"/home", "/scratch", "/scratch", "/scratch", "/config", "/data", "/state", "/cache"}
	for key, i in keys {
		if len(root)+len(leaves[i]) >= MAX_PATH {
			return .Path
		}
		cur := Cursor{data = storage[i][:]}
		put_bytes(&cur, transmute([]u8)key)
		put_bytes(&cur, transmute([]u8)root)
		put_bytes(&cur, transmute([]u8)leaves[i])
		home := string(cur.data[len(key):cur.offset])
		fd, st, err := walk(home, true, end)
		if err != .None {
			return err
		}
		if err = close_fd(&fd); err != .None {
			return err
		}
		if !private_mode(st) || native_pin(st).mode != 0o40700 {
			return .Path
		}
		env[i] = cstring(raw_data(storage[i][:]))
	}
	st, named: px.stat_t
	fd, opened, err := walk(path_text(&p.sibling.path), false, end)
	if err != .None do return err
	if px.fstat(client.image, &st) != {} || !same_file(st, opened) {
		cleanup(&client.wire, close_fd(&fd))
		return .Path
	}
	err = close_fd(&fd)
	if err != .None do return err
	if px.posix_spawn(&client.pid, path, a, attr, raw_data(argv[:]), raw_data(env[:])) != {} do return .Spawn
	if client.pid <= 1 do return .Spawn
	client.wire.evidence.pid = client.pid
	if px.getpgid(client.pid) != client.pid do return .Group
	if err = running_image(client.pid, &p.sibling, end); err != .None do return err
	if px.fstat(client.image, &named) != {} || !same_file(st, named) do return .Path
	return .None
}

open :: proc(client: ^Client, plan: ^Plan, parent_fds: Parent_Fds, allocator := context.allocator) -> Error {
	ch := &client.wire
	if ch.phase != .Fresh || plan.used do return .State
	ch.input, ch.output, client.image = -1, -1, -1
	ch.phase = .Closing
	plan.used = true
	client.plan = plan^
	client.parent = parent_fds
	p := &client.plan.projection
	ch.end = p.end
	private_route, route_err := plan_route(&client.plan)
	if route_err != .None || !private_route || !identity_valid(p.id) || !budget_valid(p) {
		return failed(ch, .Record)
	}
	now, clock_err := now_ms()
	if clock_err != .None do return failed(ch, clock_err)
	end, err := ordinary_end(now, p.end-STEP_MS)
	if err != .None do return failed(ch, err)
	err = open_bound(client, end, allocator)
	if err == .None && ch.evidence.cleanup_count != 0 do err = .Cleanup
	if err == .None && px.kill(client.pid, .SIGCONT) != {} do err = .Spawn
	if err == .None {
		_, err = remaining(end)
	}
	if err != .None {
		failed(ch, err)
		abort(client)
		return err
	}
	ch.phase = .Ready
	return .None
}

@(private)
open_bound :: proc(client: ^Client, end: u64, allocator: mem.Allocator) -> Error {
	ch := &client.wire
	p := &client.plan.projection
	err := sealed_plan(&client.plan, end)
	if err != .None do return err
	if err = running_image(px.getpid(), &client.plan.runner, end); err != .None do return err
	if err = verify_image(&client.plan.trace, false, client.plan.trace_size, end); err != .None do return err
	got, projection_sha, projection_err := read_projection(PROJECTION_FD, end)
	if projection_err != .None || !matches_projection(&got, p) do return first_error(projection_err, .Identity)
	client.projection_consumed = true
	client.projection_sha = projection_sha
	projection := PROJECTION_FD
	defer cleanup(ch, close_fd(&projection))
	if px.fcntl(projection, .SETFD, c.int(1)) < 0 do return .Record
	if err = load_wait_ledger(client, end, allocator); err != .None do return err
	if err = alloc_wire(ch, p, allocator); err != .None do return err
	return open_channels(client, end)
}

@(private)
open_channels :: proc(client: ^Client, end: u64) -> Error {
	ch := &client.wire
	p := &client.plan.projection
	err: Error
	if err = verify_root(&p.root, end); err != .None do return err
	if p.worker != (Image{}) {
		if err = verify_image(&p.worker, true, 0, end); err != .None {
			return err
		}
	}
	client.image, err = verify_open_image(&p.sibling, true, 0, end)
	if err != .None do return err
	parent := &client.parent
	if p.id.lane == .Approval {
		if !approval_layout(parent, p.root.pin) do return .Parent
		client.parent_armed = true
	} else if parent.service != nil || parent.interests != nil || parent.peer != 0 || parent.approval != {} {
		return .Parent
	}
	to_child, from_child: [2]px.FD
	if px.pipe(&to_child) != {} do return .Spawn
	ch.output = to_child[1]
	defer cleanup(ch, close_fd(&to_child[0]))
	if !wire_setup(to_child[0], false) || !wire_setup(ch.output, true) do return .Spawn
	if px.pipe(&from_child) != {} do return .Spawn
	ch.input = from_child[0]
	defer cleanup(ch, close_fd(&from_child[1]))
	if !wire_setup(ch.input, false) || !wire_setup(from_child[1], true) do return .Spawn
	return launch(client, to_child[0], from_child[1], end)
}

@(private)
exchange_frame :: proc(client: ^Client, index: u32, request: []u8, deadline: u64, window: ^Wait_Window) -> (Frame, Error) {
	ch := &client.wire
	if ch.phase != .Ready || index != ch.index || index >= ch.id.rows do return {}, failed(ch, .State)
	if err := set_step(ch, deadline); err != .None do return {}, failed(ch, err)
	ordinary := ch.step
	if window != nil {
		if !use_wait(client, window) do return {}, failed(ch, .Timeout)
		if err := extend(ch, window.before, window.after, window.lifetime, window.original); err != .None {
			return {}, failed(ch, err)
		}
	}
	if !request_fields(ch, request) do return {}, failed(ch, .Frame)
	if err := quiet(ch.input, ch.step); err != .None do return {}, failed(ch, err)
	parent := &client.parent
	extended := ch.step
	ch.step = ordinary
	req_hash, err := send(ch, .Request, request, parent)
	ch.step = extended
	if err != .None do return {}, failed(ch, err)
	ch.request = req_hash
	frame, recv_err := receive(ch, .Reply, parent)
	if recv_err != .None do return {}, failed(ch, recv_err)
	status := reply_status(ch, frame.body)
	if status == 0 do return {}, failed(ch, .Frame)
	if status != 1 {
		return frame, failed(ch, .Remote) // Borrowed failure payload remains available until abort.
	}
	if err = quiet(ch.input, ch.step); err != .None do return {}, failed(ch, err)
	ch.phase = .Compare
	return frame, .None
}

exchange :: proc(client: ^Client, index: u32, request: []u8, deadline: u64) -> ([]u8, Error) {
	frame, err := exchange_frame(client, index, request, deadline, nil)
	return frame.body, err
}

exchange_expiry :: proc(client: ^Client, index: u32, request: []u8, deadline: u64, window: Wait_Window) -> ([]u8, Error) {
	win := window
	frame, err := exchange_frame(client, index, request, deadline, &win)
	return frame.body, err
}

checkpoint :: proc(client: ^Client) -> Error {
	ch := &client.wire
	if ch.phase != .Compare do return failed(ch, .State)
	if err := quiet(ch.input, ch.step); err != .None do return failed(ch, err)
	ch.index += 1
	ch.phase = .Ready
	return .None
}

finish :: proc(client: ^Client) -> Error {
	ch := &client.wire
	if ch.phase != .Ready || ch.index != ch.id.rows do return failed(ch, .State)
	err := close_request(client, max(u64))
	if err == .None do err = collect_closed(client)
	if err != .None {
		failed(ch, err)
		abort(client)
		return err
	}
	close_wire(ch)
	delete(client.waits)
	client.waits = {}
	cleanup(ch, close_fd(&client.image))
	ch.phase = .Done
	if ch.evidence.cleanup_count != 0 do return failed(ch, .Cleanup)
	return .None
}

@(private)
close_request :: proc(client: ^Client, deadline: u64) -> Error {
	ch := &client.wire
	err := set_step(ch, deadline)
	if err != .None do return err
	if err = quiet(ch.input, ch.step); err != .None do return err
	if _, err = send(ch, .Close, nil); err != .None do return err
	return close_fd(&ch.output)
}

@(private)
collect_closed :: proc(client: ^Client) -> Error {
	ch := &client.wire
	err: Error
	frame, receive_err := receive(ch, .Closed)
	if receive_err != .None do return receive_err
	cur := Cursor{data = frame.body}
	if get_be(&cur, u32) != ch.id.rows || get_be(&cur, u32) != 0 || get_be(&cur, u32) != 0 ||
	   !exact(&cur) {
		return .Cleanup
	}
	ch.evidence.closed_frame = true
	if err = eof(ch); err != .None do return err
	if err = wait_child(client, ch.step, false); err != .None do return err
	if px.killpg(client.pid, .NONE) == {} || px.errno() != .ESRCH do return .Group
	if !px.WIFEXITED(ch.evidence.status) || px.WEXITSTATUS(ch.evidence.status) != 0 do return .Exit
	p := &client.plan.projection
	if err = verify_image(&p.sibling, true, 0, ch.step); err != .None do return err
	if p.worker != (Image{}) {
		if err = verify_image(&p.worker, true, 0, ch.step); err != .None {
			return err
		}
	}
	if err = verify_root(&p.root, ch.step); err != .None do return err
	return verify_image(&client.plan.trace, false, client.plan.trace_size, ch.step)
}

abort :: proc(client: ^Client) -> Evidence {
	ch := &client.wire
	if ch.phase == .Fresh || ch.phase == .Done do return ch.evidence
	if ch.evidence.first == .Invalid do failed(ch, .Cleanup)
	close_wire(ch)
	delete(client.waits)
	client.waits = {}
	if client.parent_armed {
		client.parent_armed = false
		if px.shutdown(client.parent.peer, .RDWR) != {} && px.errno() != .ENOTCONN do cleanup(ch, .Parent)
	}
	if client.pid > 1 && !ch.evidence.reaped && !ch.evidence.uncertain {
		now, clock_err := now_ms()
		if clock_err != .None {
			cleanup(ch, clock_err)
		} else {
			cleanup(ch, stop_child(client, now))
		}
	}
	cleanup(ch, close_fd(&client.image))
	ch.phase = .Done
	return ch.evidence
}

@(private)
stop_child :: proc(client: ^Client, now: u64) -> Error {
	ch := &client.wire
	// EOF first gives the companion a chance to release gates and reap. No
	// other code may wait on this direct child or change its process group.
	grace := min(ch.end-EXPIRY_TAIL_MS, now+min(EXPIRY_TAIL_MS, max(u64)-now))
	if now < grace {
		err := wait_child(client, grace, true)
		if err != .Timeout {
			return err
		}
	}
	if ch.evidence.reaped || ch.evidence.uncertain do return .Wait
	// The PID cannot be reused while this exclusive waiter still owns it.
	if _, err := peek_child(client, ch.end); err != .None do return err
	ch.evidence.forced = true
	group := px.getpgid(client.pid)
	if group != client.pid || px.killpg(client.pid, .SIGKILL) != {} {
		cleanup(ch, .Group)
		if px.kill(client.pid, .SIGKILL) != {} && px.errno() != .ESRCH do cleanup(ch, .Group)
	}
	err := wait_child(client, min(ch.end, now+min(STEP_MS, max(u64)-now)), true)
	if err == .None && (px.killpg(client.pid, .NONE) == {} || px.errno() != .ESRCH) {
		cleanup(ch, .Group)
	}
	return err
}

accept :: proc(server: ^Server, lane: Lane, allocator := context.allocator) -> Error {
	ch := &server.wire
	if ch.phase != .Fresh do return .State
	ch.input, ch.output = 10, 11
	ch.phase = .Closing
	err := accept_projection(server, lane, allocator)
	record := RECORD_FD
	cleanup(ch, close_fd(&record))
	if err == .None && ch.evidence.cleanup_count != 0 do err = .Cleanup
	if err != .None {
		failed(ch, err)
		abort_server(server)
		return err
	}
	ch.phase = .Ready
	return .None
}

@(private)
accept_projection :: proc(server: ^Server, lane: Lane, allocator: mem.Allocator) -> Error {
	now, err := now_ms()
	if err != .None do return err
	end, limit_err := ordinary_end(now, max(u64))
	if limit_err != .None do return limit_err
	p, projection_sha, record_err := read_projection(RECORD_FD, end)
	if record_err != .None || p.id.lane != lane do return first_error(record_err, .Identity)
	end = min(end, p.end-STEP_MS)
	if pid_path(px.getpid(), raw_data(p.sibling.path[:]), MAX_PATH) <= 0 || p.sibling.path[MAX_PATH-1] != 0 ||
	   px.getcwd(raw_data(p.root.path[:]), MAX_PATH) == nil || p.root.path[MAX_PATH-1] != 0 {
		return .Path
	}
	if p.worker != (Image{}) do p.worker.path = worker_path(&p.sibling.path)
	server.p = p
	server.projection_sha = projection_sha
	if err = running_image(px.getpid(), &p.sibling, end); err != .None do return err
	if err = verify_root(&p.root, end); err != .None do return err
	if p.worker != (Image{}) {
		if err = verify_image(&p.worker, true, 0, end); err != .None {
			return err
		}
	}
	ch := &server.wire
	if !wire_setup(ch.input, false) || !wire_setup(ch.output, true) do return .Path
	return alloc_wire(ch, &server.p, allocator)
}

Request :: struct {
	index: u32,
	frame: Frame,
	closing: bool,
}

next :: proc(server: ^Server) -> (Request, Error) {
	ch := &server.wire
	if ch.phase != .Ready do return {}, failed(ch, .State)
	if err := set_step(ch, max(u64)); err != .None do return {}, failed(ch, err)
	at_end := ch.index == ch.id.rows
	frame, err := receive(ch, .Close if at_end else .Request)
	if err != .None do return {}, failed(ch, err)
	if at_end {
		if err = eof(ch); err != .None {
			return {}, failed(ch, err)
		}
		ch.phase = .Closing
		return {index = ch.index, closing = true}, .None
	}
	if !request_fields(ch, frame.body) do return {}, failed(ch, .Frame)
	if err = quiet(ch.input, ch.step); err != .None do return {}, failed(ch, err)
	ch.request = frame.hash
	ch.phase = .Reply
	return {index = ch.index, frame = frame}, .None
}

extend_reply :: proc(server: ^Server, window: Wait_Window) -> Error {
	ch := &server.wire
	if ch.phase != .Reply do return failed(ch, .State)
	if err := extend(ch, window.before, window.after, window.lifetime, window.original); err != .None {
		return failed(ch, err)
	}
	return .None
}

reply :: proc(server: ^Server, body: []u8) -> Error {
	ch := &server.wire
	if ch.phase != .Reply do return failed(ch, .State)
	status := reply_status(ch, body)
	if status == 0 do return failed(ch, .Frame)
	if err := quiet(ch.input, ch.step); err != .None do return failed(ch, err)
	if _, err := send(ch, .Reply, body); err != .None do return failed(ch, err)
	if status != 1 do return failed(ch, .Remote)
	ch.index += 1
	ch.phase = .Ready
	return .None
}

// The fixture must have finished its own cleanup before certifying counts.
closed :: proc(server: ^Server, cleanup_errors, live_resources: u32) -> Error {
	ch := &server.wire
	if ch.phase != .Closing do return failed(ch, .State)
	if err := verify_root(&server.p.root, ch.step); err != .None do return failed(ch, err)
	data: [12]u8
	cur := Cursor{data = data[:]}
	put_be(&cur, ch.index)
	put_be(&cur, cleanup_errors)
	put_be(&cur, live_resources)
	if _, err := send(ch, .Closed, data[:]); err != .None do return failed(ch, err)
	close_wire(ch)
	if cleanup_errors != 0 || live_resources != 0 || ch.evidence.cleanup_count != 0 do return failed(ch, .Cleanup)
	ch.phase = .Done
	return .None
}

abort_server :: proc(server: ^Server) -> Evidence {
	ch := &server.wire
	if ch.phase != .Fresh && ch.phase != .Done {
		if ch.evidence.first == .Invalid do failed(ch, .Cleanup)
		close_wire(ch)
		ch.phase = .Done
	}
	return ch.evidence
}
