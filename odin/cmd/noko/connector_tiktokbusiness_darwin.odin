#+build darwin
package main

import "core:crypto"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../approot"
import auth "../../connectors/auth"
import files "../../connectors/intentstore"
import secret "../../connectors/secret"
import sa "../../connectors/socialauth"
import fx "../../connectors/soceffects"
import tr "../../connectors/transport"
import tt "../../connectors/tiktokbusiness"
import spec "../../connectors/tiktokbusiness/spec"
import rh "../../runhost"

@(private)
TikTok_Business_Host :: struct {
	root, dir: posix.FD,
	store: auth.Store,
	key: fx.Digest,
	account: sa.Env,
	family: tt.Host,
	work: ^rh.Native_Dispatch,
	deadline: time.Tick,
}

@(private)
tiktokbusiness_cancel: tr.Cancel

@(private)
tiktokbusiness_signal :: proc "c" (_: posix.Signal) {tr.cancel(&tiktokbusiness_cancel)}

@(private)
tiktokbusiness_now :: proc(_: rawptr) -> i64 {return time.to_unix_seconds(time.now())}

@(private)
tiktokbusiness_active :: proc(user: rawptr) -> bool {
	h := (^TikTok_Business_Host)(user)
	if time.tick_diff(time.tick_now(), h.deadline) <= 0 {return false}
	if h.work != nil {return h.work.active(h.work.live_ctx)}
	return !tr.cancelled(&tiktokbusiness_cancel)
}

@(private)
tiktokbusiness_live :: proc(user: rawptr) -> bool {
	h := (^TikTok_Business_Host)(user)
	if !tiktokbusiness_active(h) || (h.work != nil && !h.work.live(h.work.live_ctx)) {return false}
	if h.dir < 0 {return true}
	a, b: posix.stat_t
	return files.private_directory(h.dir) && posix.fstat(h.dir, &a) == .OK &&
		posix.fstatat(h.root, "tiktok-business", &b, {.SYMLINK_NOFOLLOW}) == .OK &&
		a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

@(private)
tiktokbusiness_open :: proc(h: ^TikTok_Business_Host, login, journal, input: bool,
                            work: ^rh.Native_Dispatch, a: mem.Allocator, credentials := true, preview_account := "") -> bool {
	h^ = {root = -1, dir = -1, work = work, deadline = time.tick_add(time.tick_now(), 120*time.Second)}
	if work != nil {h.deadline = work.deadline}
	home := os.get_env("HOME", a)
	root, ready := approot.open(home, .App, login)
	if ready != .Ready {return false}
	h.root = posix.FD(root)
	success := false
	defer if !success {_ = tiktokbusiness_close(h)}
	absolute: [approot.MAX_PATH]u8
	path, located := approot.locate(home, .App, absolute[:])
	if !located {return false}
	if credentials {
		access, err := strings.concatenate({path, "/credentials"}, a)
		if err != nil {return false}
		open_store, opened := auth.open(access, login)
		delete(access, a)
		if opened != .Ok {return false}
		h.store = open_store
	}
	h.account = {store = &h.store, owner = rh.NATIVE_CATALOG_OWNER, catalog = tt.catalog, scopes_allow = tt.scopes_allow,
		now = tiktokbusiness_now, gate = {h, tiktokbusiness_live, tiktokbusiness_active, h.deadline}}
	if preview_account != "" {
		// Preview journal provisioning requires an existing writer account.
		// The connector still binds the exact operation and target before issuing approval.
		summary, status := sa.observe(&h.account, .TikTok_Writer, preview_account)
		defer auth.summary_destroy(&summary)
		if status != .Ok || summary.state != .Active {return false}
	}
	if journal || input {
		if preview_account != "" {
			made := posix.mkdirat(h.root, "tiktok-business", {.IRUSR, .IWUSR, .IXUSR})
			if made != .OK && posix.errno() != .EEXIST {return false}
			if posix.fsync(h.root) != .OK {return false}
		}
		h.dir = posix.openat(h.root, "tiktok-business", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !files.private_directory(h.dir) {return false}
	}
	policy_root: string
	if input {
		err: mem.Allocator_Error
		policy_root, err = strings.concatenate({path, "/tiktok-business"}, a)
		if err != nil {return false}
	}
	if journal {
		if !files.read(h.dir, "tiktok-signing-v1.key", h.key[:]) {
			if preview_account == "" {return false}
			key: fx.Digest
			defer mem.zero_explicit(&key, size_of(key))
			crypto.rand_bytes(key[:])
			if key == {} {return false}
			_ = files.create_once(h.dir, "tiktok-signing-v1.key", key[:])
			if !files.read(h.dir, "tiktok-signing-v1.key", h.key[:]) || posix.fsync(h.dir) != .OK {return false}
		}
		if h.key == {} {return false}
	}
	cancel := &tiktokbusiness_cancel if work == nil else (^tr.Cancel)(work.cancel)
	h.family = {
		auth = &h.account, input_root = h.dir, input_policy_root = policy_root,
		effects = {user = h, dir = h.dir, key = &h.key, deadline = h.deadline, live = tiktokbusiness_live, cancel = cancel},
	}
	success = tiktokbusiness_active(h)
	return success
}

@(private)
tiktokbusiness_close :: proc(h: ^TikTok_Business_Host) -> bool {
	auth.close(&h.store)
	mem.zero_explicit(&h.key, size_of(h.key))
	closed := h.dir < 0 || posix.close(h.dir) == .OK
	root_closed := h.root < 0 || posix.close(h.root) == .OK
	h.dir, h.root = -1, -1
	return closed && root_closed
}

@(private)
tiktokbusiness_error :: proc(code: int) -> int {
	switch code {
	case 2: return service_error("noko: tiktok-business: invalid arguments or missing exact grant\n", 2)
	case 3: return service_error("noko: tiktok-business: exact account, approval or file authorization refused\n", 3)
	case 4: return service_error("noko: tiktok-business: provider reply incomplete or delivery uncertain; inspect private status before another action\n", 4)
	case: return service_error("noko: tiktok-business: local input, storage, transport or output failed\n", 1)
	}
}

@(private)
tiktokbusiness_display :: proc(n: int, result: fx.Outcome, out: []u8, closed: bool) -> int {
	if !closed {return tiktokbusiness_error(1)}
	if n > 0 {
		if code := help_write(string(out[:n])); code != 0 {return code}
	}
	switch result.category {
	case .Complete: return 0
	case .Invalid: return tiktokbusiness_error(2)
	case .Denied: return tiktokbusiness_error(3)
	case .Rejected: return service_error("noko: tiktok-business: provider rejected the request\n", 4)
	case .Partial, .Pending, .Unknown: return tiktokbusiness_error(4)
	case .Unsent: return tiktokbusiness_error(1)
	}
	return tiktokbusiness_error(1)
}

@(private)
tiktokbusiness_private_login :: proc(user: rawptr, profile: sa.Profile, account: string) -> auth.Status {
	h := (^TikTok_Business_Host)(user)
	input: posix.stat_t
	if posix.isatty(0) || posix.fstat(0, &input) != .OK {return .Unsafe}
	if u32(transmute(posix._mode_t)input.st_mode) & 0o170000 == 0o100000 &&
	   !files.private_input_stat(0, &input) {return .Unsafe}
	memory, reserved := make([]u8, 2*1024*1024)
	if reserved != nil {return .Memory}
	defer {mem.zero_explicit(raw_data(memory), len(memory)); delete(memory)}
	arena: mem.Arena
	mem.arena_init(&arena, memory)
	a := mem.arena_allocator(&arena)
	packet, allocated := make([]u8, spec.INPUT_LIMIT+1)
	if allocated != nil {return .Memory}
	defer {mem.zero_explicit(raw_data(packet), len(packet)); delete(packet)}
	used := 0
	for used < len(packet) {
		if !tiktokbusiness_active(h) {return .Cancelled}
		ready := posix.pollfd{fd = 0, events = {.IN}}
		seen := posix.poll(&ready, 1, 100)
		if seen == 0 || seen < 0 && posix.errno() == .EINTR {continue}
		if seen < 0 || .ERR in ready.revents || .NVAL in ready.revents {return .IO}
		if .IN not_in ready.revents && .HUP not_in ready.revents {return .IO}
		left := len(packet)-used
		n := posix.read(0, raw_data(packet[used:]), uint(left))
		if n < 0 && posix.errno() == .EINTR && tiktokbusiness_active(h) {continue}
		if n < 0 || !tiktokbusiness_active(h) {return .Cancelled}
		if n == 0 {break}
		used += n
	}
	if used > spec.INPUT_LIMIT {return .Invalid}
	policy, token, proof, expiry, decoded := tt.decode_login(packet[:used], h.account.owner, a)
	if !decoded {return .Invalid}
	defer sa.policy_destroy(&policy, a)
	defer secret.destroy(&token)
	defer secret.destroy(&proof)
	if policy.account != account || policy.profile != profile {return .Conflict}
	summary, status := sa.observe(&h.account, profile, account)
	defer auth.summary_destroy(&summary)
	if status != .Ok && status != .Absent {return status}
	_, result := tt.import_login(&h.family, policy, token, proof, expiry,
		{summary.state, summary.generation, summary.login})
	return result
}

@(private)
tiktokbusiness_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != spec.FAMILY {return 0, false}
	switch args[1] {
	case "auth":
		return help_write("auth login|status|logout --account ALIAS --role reader|writer\nLogin consumes the owner-approved private packet on stdin. Reimport to replace expired credentials.\n"), true
	case "catalog":
		return help_write("catalog show\nList the nine native TikTok Business operations.\n"), true
	case "config":
		return help_write("config validate [--config FILE --read-grant FILE]\nCheck a private profile inventory. The default is profiles.json in the family input directory.\n"), true
	}
	return 0, false
}

@(private)
tiktokbusiness_catalog :: proc() -> int {
	buf: [512]u8
	cursor := copy(buf[:], "{\"operations\":[")
	for row, i in spec.ROWS {
		if i != 0 {cursor += copy(buf[cursor:], ",")}
		cursor += copy(buf[cursor:], "\"")
		cursor += copy(buf[cursor:], row.name)
		cursor += copy(buf[cursor:], "\"")
	}
	cursor += copy(buf[cursor:], "]}\n")
	return help_write(string(buf[:cursor]))
}

@(private)
tiktokbusiness_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != spec.FAMILY {return 0, false}
	if len(args) < 2 {return tiktokbusiness_error(2), true}
	if args[1] == "catalog" {
		if len(args) == 3 && args[2] == "show" {return tiktokbusiness_catalog(), true}
		return tiktokbusiness_error(2), true
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	if args[1] == "config" {
		path := "profiles.json"
		if len(args) < 3 || args[2] != "validate" {return tiktokbusiness_error(2), true}
		if len(args) != 3 {
			if len(args) != 7 || args[3] != "--config" || args[5] != "--read-grant" ||
			   args[4] != args[6] || !tt.input_path(args[4]) {return tiktokbusiness_error(2), true}
			path = args[4]
		}
		host: TikTok_Business_Host
		if !tiktokbusiness_open(&host, false, false, true, nil, a, false) {return tiktokbusiness_error(1), true}
		bytes, read := tt.read_private(host.dir, path, a)
		closed := tiktokbusiness_close(&host)
		if !closed || !read || !tt.config_valid(string(bytes), a) {return tiktokbusiness_error(2), true}
		return help_write("{\"valid\":true}\n"), true
	}
	if args[1] == "auth" {
		command, ok := sa.parse_auth(.TikTok_Business, args[2:])
		if !ok || command.verb == .Refresh || command.verb != .Help && !spec.alias_valid(command.account) {
			return tiktokbusiness_error(2), true
		}
		if command.verb == .Help {return tiktokbusiness_help(args)}
		posix.signal(.SIGINT, tiktokbusiness_signal)
		posix.signal(.SIGTERM, tiktokbusiness_signal)
		host: TikTok_Business_Host
		if !tiktokbusiness_open(&host, command.verb == .Login, false, false, nil, a) {return tiktokbusiness_error(3), true}
		out: [512]u8
		code, n := sa.run_auth(&host.account, .TikTok_Business, args[2:], out[:], tiktokbusiness_private_login, &host)
		if !tiktokbusiness_close(&host) {return tiktokbusiness_error(1), true}
		if n > 0 && help_write(string(out[:n])) != 0 {return 1, true}
		return code, true
	}
	command, parsed := tt.parse(args[1:], a)
	if !parsed {return tiktokbusiness_error(2), true}
	posix.signal(.SIGINT, tiktokbusiness_signal)
	posix.signal(.SIGTERM, tiktokbusiness_signal)
	if command.mode == .Snapshot {return tiktokbusiness_workflow_snapshot(command), true}
	host: TikTok_Business_Host
	preview_account := command.account if command.mode == .Preview else ""
	if !tiktokbusiness_open(&host, false, command.mode != .Read, command.input != "", nil, a, preview_account = preview_account) {
		return tiktokbusiness_error(3), true
	}
	capacity := 4*spec.BODY_LIMIT + 1024 if command.mode == .Read else 1024
	out, allocated := make([]u8, capacity, a)
	if allocated != nil {_ = tiktokbusiness_close(&host); return tiktokbusiness_error(1), true}
	n, outcome := tt.run(&host.family, {command = command}, out, context.allocator)
	return tiktokbusiness_display(n, outcome, out, tiktokbusiness_close(&host)), true
}

@(init, private)
register_tiktokbusiness_cli :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, tiktokbusiness_help, tiktokbusiness_run})
}
