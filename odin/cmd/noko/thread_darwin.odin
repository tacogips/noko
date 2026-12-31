package main

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../approot"
import auth "../../connectors/auth"
import journal "../../connectors/intentstore"
import registry "../../connectors/registry"
import secret "../../connectors/secret"
import accounts "../../connectors/socialauth"
import effects "../../connectors/soceffects"
import threads "../../connectors/thread"
import spec "../../connectors/thread/spec"
import transport "../../connectors/transport"
import rh "../../runhost"

@(init, private)
thread_cli_register :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, thread_family_help, thread_family_run})
}

@(private)
thread_family_help :: proc(args: []string) -> (int, bool) {
	if len(args) != 3 || args[0] != spec.FAMILY {return 0, false}
	switch args[1] {
	case "auth": return help_write(accounts.Auth_Help), true
	case "webhook-inspect":
		return help_write("noko connector thread webhook-inspect --input PATH --read-grant PATH\n"), true
	case "health", "schema", "scopes", "catalog", "capabilities", "version":
		return help_write("This command reports local Threads connector metadata.\n"), true
	}
	return 0, false
}

@(private)
Thread_Host :: struct {
	root, dir: posix.FD,
	private_root: [approot.MAX_PATH]u8,
	private_root_n: int,
	key: effects.Digest,
	owner: [160]u8,
	env: accounts.Env,
	effect: effects.Context,
	store: auth.Store,
	store_open: bool,
	host: threads.Host,
	dispatch: ^rh.Native_Dispatch,
	local_only: bool,
	device, inode: u64,
}

@(private)
thread_now :: proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())}

@(private)
thread_active :: proc(user: rawptr) -> bool {
	state := (^Thread_Host)(user)
	if transport.cancelled(&service_cancel) || time.tick_diff(time.tick_now(), state.effect.deadline) <= 0 {return false}
	d := state.dispatch
	return d == nil || d.active(d.live_ctx)
}

@(private)
thread_live :: proc(user: rawptr) -> bool {
	state := (^Thread_Host)(user)
	d := state.dispatch
	if !thread_active(user) {return false}
	return d == nil || d.live(d.live_ctx)
}

@(private)
thread_authorize :: proc(user: rawptr, request: effects.Authorization) -> bool {
	state := (^Thread_Host)(user)
	if request.access.family != .Thread || !thread_active(user) {return false}
	if request.http_authority != "" && (state.local_only || request.http_authority != spec.HOST) {return false}
	return true // The family checks exact wires and all role, grant and policy bindings.
}

@(private)
thread_open :: proc(state: ^Thread_Host, credential_create, journal_open, journal_create: bool,
                     dispatch: ^rh.Native_Dispatch, a: mem.Allocator) -> bool {
	state.root, state.dir, state.dispatch = -1, -1, dispatch
	home := os.get_env("HOME", a)
	defer delete(home, a)
	path, located := approot.locate(home, .App, state.private_root[:])
	if !located {return false}
	state.private_root_n = len(path)
	root, root_status := approot.open(home, .App, credential_create)
	if root_status != .Ready {return false}
	state.root = posix.FD(root)
	info: posix.stat_t
	if posix.fstat(state.root, &info) != .OK {return false}
	state.device, state.inode = u64(info.st_dev), u64(info.st_ino)
	owner := fmt.bprintf(state.owner[:], "%d:%d:%d", posix.geteuid(), state.device, state.inode)
	credentials, err := strings.concatenate({path, "/credentials"}, a)
	if err != nil {return false}
	defer delete(credentials, a)
	opened, status := auth.open(credentials, credential_create)
	if status != .Ok {return false}
	state.store, state.store_open = opened, true
	deadline := time.tick_add(time.tick_now(), 120 * time.Second)
	if dispatch != nil && time.tick_diff(dispatch.deadline, deadline) > 0 {deadline = dispatch.deadline}
	state.env = {store = &state.store, owner = owner, catalog = threads.catalog, scopes_allow = thread_scopes_allow,
		now = thread_now, gate = {state, thread_live, thread_active, deadline}}
	state.effect = {user = state, dir = -1, cancel = &service_cancel, deadline = deadline, live = thread_live,
		authorize = thread_authorize, wall_seconds = thread_now}
	if journal_open {
		state.dir = thread_private_dir(state.root, "thread-intents", journal_create)
		if state.dir < 0 {return false}
		if !journal.read(state.dir, "thread-signing-v1.key", state.key[:]) {
			if !journal_create {return false}
			crypto.rand_bytes(state.key[:])
			if state.key == {} {return false}
			result := journal.create_once(state.dir, "thread-signing-v1.key", state.key[:])
			if result != .Durable &&
				(result != .Exists || !journal.read(state.dir, "thread-signing-v1.key", state.key[:])) {return false}
		}
		if state.key == {} {return false}
		state.effect.dir, state.effect.key = state.dir, &state.key
	}
	state.host = {&state.env, &state.effect}
	return true
}

@(private)
thread_private_dir :: proc(root: posix.FD, name: cstring, create: bool) -> posix.FD {
	if create {
		status := posix.mkdirat(root, name, {.IRUSR, .IWUSR, .IXUSR})
		if status != .OK && status != .EEXIST {return -1}
		if status == .OK && posix.fsync(root) != .OK {return -1}
	}
	fd := posix.openat(root, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if journal.private_directory(fd) {return fd}
	if fd >= 0 {_ = posix.close(fd)}
	return -1
}

@(private)
thread_close :: proc(state: ^Thread_Host) -> bool {
	if state.store_open {auth.close(&state.store)}
	mem.zero_explicit(&state.key, size_of(state.key))
	good := state.dir < 0 || posix.close(state.dir) == .OK
	if state.root >= 0 && posix.close(state.root) != .OK {good = false}
	state.root, state.dir, state.store_open = -1, -1, false
	return good
}

@(private)
thread_scopes_allow :: proc(p: accounts.Profile, origin: accounts.Origin, kind: accounts.Credential_Kind,
                             right: accounts.Right, scopes: string) -> bool {
	if !threads.catalog(p, origin, right) {return false}
	#partial switch p {
	case .Threads_App: return kind == .Application && scopes == ""
	case .Threads_Reader, .Threads_Writer:
		return kind == .Bearer && scopes == accounts.profile_info(p).scopes
	}
	return false
}

@(private)
thread_family_run :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != spec.FAMILY {return 2, true}
	switch args[1] {
	case "auth": return thread_auth(args[2:]), true
	case "health", "schema", "catalog", "capabilities", "scopes", "version":
		if len(args) != 2 {return 2, true}
		return thread_local(args[1]), true
	case "webhook-inspect": return thread_inspect(args[2:]), true
	}
	call, ok := spec.parse(args[1:])
	if !ok {return service_error("noko: invalid Threads arguments or grants\n", 2), true}
	if call.mode == .Saved_Preview {return thread_snapshot_preview(&call), true}
	return thread_standalone(call), true
}

@(private)
thread_local :: proc(command: string) -> int {
	switch command {
	case "version": return help_write("thread native contract 1\n")
	case "health": return help_write("Threads local command metadata available\n")
	case "scopes":
		for profile in ([?]accounts.Profile{.Threads_Reader, .Threads_Writer, .Threads_App, .Threads_Webhook}) {
			if help_write(accounts.role_text(profile)) != 0 || help_write(" ") != 0 ||
			   help_write(accounts.profile_info(profile).scopes) != 0 || help_write("\n") != 0 {return 1}
		}
		return 0
	case "schema", "catalog", "capabilities":
		family, found := registry.find(spec.FAMILY)
		if !found {return 1}
		return connector_social_blocks(family.social.operations)
	}
	return 2
}

@(private)
thread_standalone :: proc(call: spec.Invocation) -> int {
	a := context.allocator
	entry := spec.row(call.id)
	if entry.mode == .Object || entry.mode == .Collection || entry.mode == .Effect {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, a, a)
		_, fits := threads.build_wire(call.id, call.operands, nil, mem.dynamic_arena_allocator(&arena))
		mem.dynamic_arena_destroy(&arena)
		if !fits {return service_error("noko: Threads request exceeds its wire bounds\n", 2)}
	}
	buffer_size := spec.RESPONSE_BYTES + 1 if entry.mode == .Object || entry.mode == .Collection else spec.WIRE_BYTES + 256
	if entry.mode == .File {buffer_size = spec.WEBHOOK_BYTES * 2}
	output, err := make([]u8, buffer_size, a)
	if err != nil {return 1}
	defer delete(output, a)
	if entry.mode == .Intent {
		n, ok := threads.intent_link(call.id, call.operands, output)
		if !ok {return 2}
		return help_write(string(output[:n]))
	}
	state: Thread_Host
	n: int
	outcome: effects.Outcome
	if call.id == .Auth_Url {
		root, status := approot.open(os.get_env("HOME", context.temp_allocator), .App, false)
		if status != .Ready {return 3}
		state.root = posix.FD(root)
		state.effect.deadline = time.tick_add(time.tick_now(), 120*time.Second)
		n, outcome.category = thread_private_command(&state, call, output, a)
		if posix.close(state.root) != .OK {return 1}
	} else {
		open_journal := entry.mode == .Effect || entry.mode == .File
		if !thread_open(&state, false, open_journal, call.mode == .Preview || entry.mode == .File, nil, a) {
			_ = thread_close(&state)
			return service_error("noko: Threads account or journal unavailable\n", 3)
		}
		if entry.mode == .Private || entry.mode == .File {
			n, outcome.category = thread_private_command(&state, call, output, a)
		} else {
			n, outcome = threads.invoke(&state.host, call, {}, {}, output, a)
		}
		if !thread_close(&state) {return 1}
	}
	if n > 0 && help_write(string(output[:n])) != 0 {return 1}
	switch outcome.category {
	case .Complete: return 0
	case .Invalid: return service_error("noko: invalid Threads operation\n", 2)
	case .Denied: return service_error("noko: Threads authorization refused\n", 3)
	case .Pending: return service_error("noko: Threads operation pending\n", 4)
	case .Unknown, .Partial: return service_error("noko: Threads result unresolved\n", 1)
	case .Unsent, .Rejected: return service_error("noko: Threads operation did not complete\n", 1)
	}
	return 1
}
