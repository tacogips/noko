#+build darwin
package main

import "core:c"
import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

WORKSPACE_FD :: posix.FD(3)
INSTALL_FD :: posix.FD(4)
CHANNEL_FD :: posix.FD(5)
RUN_FD :: posix.FD(6)
SOURCE_FD :: posix.FD(7)
TOOLCHAIN_FD :: posix.FD(8)
WIRE_SIZE :: 474
MAGIC :: "NOKODLV1"
@(private)
APPROVAL_WINDOW_NS :: 600_000_000_000

foreign import launcher_libc "system:c"
@(default_calling_convention = "c")
foreign launcher_libc {
	@(link_name = "clock_gettime_nsec_np")
	clock_ns :: proc(clock: c.int) -> u64 ---
	@(link_name = "getpeereid")
	peer_eid :: proc(fd: c.int, uid: ^posix.uid_t, gid: ^posix.gid_t) -> c.int ---
	@(link_name = "flock")
	lock_directory :: proc(fd, operation: c.int) -> c.int ---
}

Ticket :: struct {
	run_root, workspace_root, install_root: dd.Root_ID,
	caller, run, nonce, transaction: dd.ID,
	deadline: u64,
	args_digest: dd.Digest,
	compatible_source, compatible_target: dd.Bundle_Pin,
	icon_digest: dd.Digest,
	build_inputs: local.Build_Inputs,
}

Session :: struct {
	ticket: Ticket,
	request: dd.Request,
	grant: dd.Grant,
	workspace: local.Workspace,
	root: local.Root,
	run: local.Workspace,
	acquired, consumed: bool,
	ticket_time, snapshot_time, grant_time, send_time, reply_time, enactment_time: u64,
	version: [dd.MAX_VERSION_BYTES]u8,
	version_size: int,
	current_description: dd.Bundle_Pin,
	current_build_number: u64,
}

args_digest :: proc(args: []string) -> dd.Digest {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	separator := [1]u8{0}
	for arg in args {
		sha2.update(&hash, transmute([]u8)arg)
		sha2.update(&hash, separator[:])
	}
	digest: dd.Digest
	sha2.final(&hash, digest[:])
	return digest
}

@(private)
ticket_args_match :: proc(args: []string, expected: dd.Digest) -> bool {
	for arg in args {
		if strings.index_byte(arg, 0) >= 0 do return false
	}
	return args_digest(args) == expected
}

wire_part :: proc(input: ^[]u8, dest: []u8) {
	copy(dest, input^[:len(dest)])
	input^ = input^[len(dest):]
}

wire_number :: proc(input: ^[]u8) -> u64 {
	n: u64
	for byte in input^[:8] do n = (n << 8) | u64(byte)
	input^ = input^[8:]
	return n
}

wire_root :: proc(input: ^[]u8) -> dd.Root_ID {
	return {wire_number(input), wire_number(input)}
}

wire_pin :: proc(input: ^[]u8) -> (pin: dd.Bundle_Pin) {
	wire_part(input, pin.generation[:])
	wire_part(input, pin.digest[:])
	return
}

@(private)
ticket_clock_live :: proc(now, prior, deadline: u64) -> bool {
	return now != 0 && now >= prior && now < deadline && deadline - now <= APPROVAL_WINDOW_NS
}

read_ticket :: proc(args: []string) -> (Ticket, u64, dd.Error) {
	// Darwin socketpair credentials are recorded when the parent creates it.
	peer: posix.pid_t
	size := posix.socklen_t(size_of(peer))
	uid: posix.uid_t
	gid: posix.gid_t
	if posix.getsockopt(CHANNEL_FD, 0, posix.Sock_Option(2), &peer, &size) != .OK ||
	   size != size_of(peer) || peer <= 1 || peer != posix.getppid() ||
	   peer_eid(c.int(CHANNEL_FD), &uid, &gid) != 0 || uid != posix.geteuid() {
		return {}, 0, .Authority
	}
	on := c.int(1)
	// SO_NOSIGPIPE lets a lost launcher become a reported refusal.
	if posix.setsockopt(CHANNEL_FD, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &on, size_of(on)) != .OK {
		return {}, 0, .Authority
	}
	bytes: [WIRE_SIZE]u8
	if !transfer(bytes[:], false) || string(bytes[:len(MAGIC)]) != MAGIC do return {}, 0, .Authority
	input := bytes[len(MAGIC):]
	t: Ticket
	t.run_root = wire_root(&input)
	t.workspace_root = wire_root(&input)
	t.install_root = wire_root(&input)
	wire_part(&input, t.caller[:])
	wire_part(&input, t.run[:])
	wire_part(&input, t.nonce[:])
	wire_part(&input, t.transaction[:])
	t.deadline = wire_number(&input)
	wire_part(&input, t.args_digest[:])
	t.compatible_source = wire_pin(&input)
	t.compatible_target = wire_pin(&input)
	wire_part(&input, t.icon_digest[:])
	b := &t.build_inputs
	b.source_fd, b.toolchain_fd = SOURCE_FD, TOOLCHAIN_FD
	b.source_id = wire_root(&input)
	b.toolchain_id = wire_root(&input)
	wire_part(&input, b.source_digest[:])
	wire_part(&input, b.toolchain_digest[:])
	wire_part(&input, b.revision[:])
	wire_part(&input, b.soko_revision[:])
	b.minimum_build_number = wire_number(&input)
	if len(input) != 2 || input[0] > 2 || input[1] > 1 do return {}, 0, .Authority
	b.mode = dd.Build_Mode(input[0])
	b.allow_test_version = input[1] == 1
	now := clock_ns(4) // CLOCK_MONOTONIC_RAW, nanoseconds.
	if !ticket_args_match(args, t.args_digest) || t.caller == {} || t.run == {} ||
	   !ticket_clock_live(now, 0, t.deadline) {
		return {}, 0, .Authority
	}
	return t, now, .None
}

transfer :: proc(bytes: []u8, writing: bool) -> bool {
	start := clock_ns(4)
	if start == 0 do return false
	event := posix.pollfd{fd = CHANNEL_FD, events = {.IN}}
	if writing do event.events = {.OUT}
	for at := 0; at < len(bytes); {
		now := clock_ns(4)
		if now < start || now - start >= 5_000_000_000 do return false
		ms := (5_000_000_000 - (now - start) + 999_999) / 1_000_000
		ready := posix.poll(&event, 1, c.int(ms))
		if ready < 0 && posix.errno() == .EINTR do continue
		if ready != 1 || event.revents & {.ERR, .HUP, .NVAL} != {} do return false
		n: int
		if writing {
			n = int(posix.write(CHANNEL_FD, raw_data(bytes[at:]), uint(len(bytes)) - uint(at)))
		} else {
			n = int(posix.read(CHANNEL_FD, raw_data(bytes[at:]), uint(len(bytes)) - uint(at)))
		}
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		if n <= 0 do return false
		at += n
	}
	return true
}

protect_descriptor :: proc(fd: posix.FD) -> bool {
	flags := posix.fcntl(fd, .GETFD)
	return flags >= 0 && posix.fcntl(fd, .SETFD, flags | 1) >= 0
}

open_session :: proc(s: ^Session, args: []string) -> dd.Error {
	if s.ticket_time != 0 do return .Authority
	for fd in WORKSPACE_FD..=RUN_FD {
		if !protect_descriptor(fd) do return .Authority
	}
	flags := posix.fcntl(CHANNEL_FD, .GETFL)
	if flags < 0 || posix.fcntl(CHANNEL_FD, .SETFL, flags | posix.O_NONBLOCK) < 0 do return .Authority
	ticket, ticket_time, received := read_ticket(args)
	if received != .None do return received
	s.ticket, s.ticket_time = ticket, ticket_time
	if s.request.verb == .Build {
		if ticket.nonce == {} || !protect_descriptor(SOURCE_FD) || !protect_descriptor(TOOLCHAIN_FD) do return .Authority
	}
	if !launcher_environment() do return .Authority

	err: dd.Error
	s.run, err = local.workspace_open(RUN_FD, ticket.run_root)
	if err != .None do return err
	s.workspace, err = local.workspace_open(WORKSPACE_FD, ticket.workspace_root)
	if err != .None do return err
	s.root, err = local.root_open(INSTALL_FD, ticket.install_root, &s.workspace)
	if err != .None do return err
	if !session_current(s) do return .Authority
	if err = local.workspace_bind_stage_metadata(&s.workspace, &s.run); err != .None do return err

	r := s.request
	if r.verb == .Build {
		if err = local.workspace_build_inputs(&s.workspace, ticket.build_inputs); err != .None do return err
	}
	if r.verb == .Build || r.verb == .Stage {
		return local.workspace_authorize(&s.workspace, {data = s, consume = consume_workspace, cancelled = cancelled})
	}
	if r.review != {} {
		if ticket.nonce == {} || ticket.transaction == {} ||
		   (r.verb == .Recover && ticket.transaction != r.transaction) {
			return .Authority
		}
		desired := r.expect.current if r.verb == .Recover else r.bundle
		s.grant = {
			caller = ticket.caller, run = ticket.run, nonce = ticket.nonce, root = ticket.install_root,
			verb = r.verb, sequence = r.expect.sequence, source = r.expect.current, desired = desired,
			transaction = ticket.transaction, review = r.review, deadline = ticket.deadline, verified = true,
		}
	}
	// lifetime: the synchronous command closes Root before its Session ends.
	return local.installer_bind(&s.root, {
		user = s, caller = ticket.caller, run = ticket.run, inspect = inspect_installed,
		decide = install_decide, source = staged_source, acquire = acquire, release = release,
		consume = consume_install, profile_compatible = profile_compatible, cancelled = cancelled,
		clock_veto = accept_install_clock,
	})
}

stat_id :: proc(st: posix.stat_t) -> dd.Root_ID {
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

named_directory :: proc(parent: posix.FD, leaf: cstring, id: dd.Root_ID) -> bool {
	st: posix.stat_t
	return posix.fstatat(parent, leaf, &st, {.SYMLINK_NOFOLLOW}) == .OK &&
		transmute(u16)st.st_mode == 0o40700 && st.st_uid == posix.geteuid() && stat_id(st) == id
}

session_current :: proc(s: ^Session) -> bool {
	run, id, re := local.workspace_descriptor(&s.run)
	_, work, we := local.workspace_descriptor(&s.workspace)
	_, install, ie := local.root_descriptor(&s.root)
	return re == .None && we == .None && ie == .None && id.device == work.device &&
		id.device == install.device && named_directory(run, "workspace", work) &&
		named_directory(run, "install", install) && lease_held(run)
}

lease_held :: proc(run: posix.FD) -> bool {
	// The launcher retains its exclusive lease and serializes every product
	// invocation. A fresh open description must contend with that lease.
	fd := posix.openat(run, ".", {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return false
	rc := lock_directory(c.int(fd), 2 | 4)
	reason := posix.errno()
	return posix.close(fd) == .OK && rc != 0 && (reason == .EWOULDBLOCK || reason == .EAGAIN)
}

cancelled :: proc(data: rawptr) -> bool {
	event := posix.pollfd{fd = CHANNEL_FD, events = {.IN}}
	for {
		n := posix.poll(&event, 1, 0)
		if n < 0 && posix.errno() == .EINTR do continue
		return n != 0
	}
}

acquire :: proc(data: rawptr, root: dd.Root_ID) -> dd.Error {
	s := (^Session)(data)
	if s.acquired || root != s.ticket.install_root || cancelled(s) || !session_current(s) do return .Authority
	s.acquired = true
	return .None
}

release :: proc(data: rawptr) -> dd.Error {
	s := (^Session)(data)
	if !s.acquired do return .Authority
	s.acquired = false
	return .None if session_current(s) else .Identity
}

profile_compatible :: proc(data: rawptr, from, to: dd.Bundle_Pin) -> bool {
	s := (^Session)(data)
	return s.acquired && !cancelled(s) && from != {} && to != {} &&
		s.ticket.compatible_source == from && s.ticket.compatible_target == to
}

@(private)
accept_install_clock :: proc(data: rawptr, cut: local.Install_Clock_Cut, grant: dd.Grant, now: u64) -> bool {
	s := (^Session)(data)
	if !s.acquired || grant != s.grant || grant.deadline != s.ticket.deadline ||
	   s.ticket_time == 0 {
		return false
	}
	prior: u64
	sample: ^u64
	switch cut {
	case .Snapshot:
		if s.consumed do return false
		prior, sample = s.ticket_time, &s.snapshot_time
	case .Grant:
		if s.consumed do return false
		prior, sample = s.snapshot_time, &s.grant_time
	case .First_Enactment:
		if !s.consumed do return false
		prior, sample = s.reply_time, &s.enactment_time
	case .Invalid:
		return false
	case:
		return false
	}
	if sample == nil || sample^ != 0 || prior == 0 ||
	   !ticket_clock_live(now, prior, s.ticket.deadline) || !session_current(s) {
		return false
	}
	sample^ = now
	return true
}

@(private)
consume :: proc(s: ^Session, prior: u64) -> dd.Error {
	if prior == 0 || s.consumed || s.ticket.nonce == {} || cancelled(s) || !session_current(s) {
		return .Authority
	}
	now := clock_ns(4)
	if !ticket_clock_live(now, prior, s.ticket.deadline) do return .Authority
	s.send_time = now
	s.consumed = true
	accepted: [1]u8
	if !transfer(s.ticket.nonce[:], true) || !transfer(accepted[:], false) ||
	   accepted[0] != 1 {
		return .Authority
	}
	now = clock_ns(4)
	if !ticket_clock_live(now, s.send_time, s.ticket.deadline) || !session_current(s) do return .Authority
	s.reply_time = now
	return .None
}

consume_workspace :: proc(data: rawptr, root: dd.Root_ID, request: dd.Request) -> dd.Error {
	s := (^Session)(data)
	if root != s.ticket.workspace_root || request != s.request ||
	   (request.verb != .Build && request.verb != .Stage) {
		return .Authority
	}
	return consume(s, s.ticket_time)
}

consume_install :: proc(data: rawptr, grant: dd.Grant) -> dd.Error {
	s := (^Session)(data)
	if !s.acquired || grant != s.grant do return .Authority
	return consume(s, s.grant_time)
}

launcher_environment :: proc() -> bool {
	path: [1024]u8
	// F_GETPATH returns the kernel's absolute name for the pinned lease root.
	if posix.fcntl(RUN_FD, posix.FCNTL_Cmd(50), raw_data(path[:])) < 0 do return false
	end := strings.index_byte(string(path[:]), 0)
	if end < 2 || path[0] != '/' do return false
	run := string(path[:end])
	leaf := run[strings.last_index_byte(run, '/')+1:]
	if !strings.has_prefix(leaf, "run.") || len(leaf) <= len("run.") do return false

	dirs := [?]struct{key, leaf: cstring}{
		{"HOME", "home"}, {"TMPDIR", "scratch"}, {"TMP", "scratch"}, {"TEMP", "scratch"},
		{"XDG_CONFIG_HOME", "config"}, {"XDG_DATA_HOME", "data"}, {"XDG_STATE_HOME", "state"},
		{"XDG_CACHE_HOME", "cache"},
	}
	for dir in dirs {
		value := string(posix.getenv(dir.key))
		component := string(dir.leaf)
		if len(value) != len(run) + 1 + len(component) || value[:len(run)] != run ||
		   value[len(run)] != '/' || value[len(run)+1:] != component {
			return false
		}
		fd, err := open_directory(RUN_FD, dir.leaf, 0o700)
		if err != .None || close_error(fd) != .None do return false
	}
	return true
}
