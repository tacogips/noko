package youtube

import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../approot"
import auth "../auth"
import google "../google"
import intents "../intentstore"
import sa "../socialauth"
import fx "../soceffects"
import transport "../transport"
import "spec"

// Single-owner local host. Initialize in its final location and close after
// all foreground calls that borrow Host or its account environment.
Local :: struct {
	host: Host,
	accounts: sa.Env,
	google_env: google.Env,
	google_peer: google.Social_Provider,
	oauth: transport.Client,
	oauth_hosts: [1]string,
	store: auth.Store,
	key: fx.Digest,
	root, journal: posix.FD,
	root_open, journal_open, store_open, oauth_open: bool,
	journal_requested, journal_create: bool,
	root_path: [approot.MAX_PATH]byte,
	owner: [32]byte,
	cancel: ^transport.Cancel,
	gate: sa.Gate,
	request: Auth_Request,
}

open_local :: proc(local: ^Local, home: string, deadline: time.Tick,
                    cancel: ^transport.Cancel, launch_gate: sa.Gate, login, journal, create: bool,
                    allocator: mem.Allocator) -> bool {
	root, status, _ := approot.open_explained(home, .App, login)
	if status != .Ready {return false}
	local.root, local.root_open = posix.FD(root), true
	if !intents.private_directory(local.root) {return false}
	root_path, located := approot.locate(home, .App, local.root_path[:])
	if !located {return false}
	credentials, err := strings.concatenate({root_path, "/credentials"}, allocator)
	if err != nil {return false}
	defer delete(credentials, allocator)
	var_status: auth.Status
	local.store, var_status = auth.open(credentials, login)
	if var_status != .Ok {return false}
	local.store_open = true
	local.journal_requested, local.journal_create = journal, create
	local.journal = -1
	local.oauth_hosts[0] = "oauth2.googleapis.com"
	if transport.client_open(&local.oauth, {hosts = local.oauth_hosts[:]}, allocator) != .None {return false}
	local.oauth_open = true
	local.cancel, local.gate = cancel, launch_gate
	owner := local.owner[:]
	// The UID is rendered as a stable account-policy owner, and access to
	// the store remains pinned to the private directory opened above.
	uid := u64be(posix.geteuid())
	encode_hex(owner[:16], mem.ptr_to_bytes(&uid))
	local.accounts = {store = &local.store, owner = string(owner[:16]), catalog = catalog,
		scopes_allow = scopes_allow, now = local_now, gate = {local, local_live, local_active, deadline}}
	local.google_env = {store = &local.store, client = &local.oauth, cancel = cancel,
		deadline = deadline, now = local_now, social_gate = &local.accounts.gate}
	local.google_peer = {&local.google_env, &local.accounts.gate}
	local.accounts.provider = google.social_provider(&local.google_peer)
	local.host = {
		accounts = &local.accounts, root = local.root, root_name = root_path, prepare_journal = open_local_journal,
		effects = {user = local, dir = local.journal, key = &local.key, cancel = cancel, deadline = deadline,
			live = local_live, wall_seconds = local_now},
	}
	return true
}

close_local :: proc(local: ^Local) -> bool {
	if local.oauth_open {transport.client_close(&local.oauth)}
	if local.store_open {auth.close(&local.store)}
	journal_ok := !local.journal_open || posix.close(local.journal) == .OK
	root_ok := !local.root_open || posix.close(local.root) == .OK
	mem.zero_explicit(&local.key, size_of(local.key))
	local^ = {}
	return journal_ok && root_ok
}

@(private)
open_local_journal :: proc(host: ^Host) -> bool {
	local := (^Local)(host.effects.user)
	if !local.journal_requested || !local_live(local) {return false}
	if local.journal_open {return host.effects.dir == local.journal}
	name :: cstring("youtube-intents-v1")
	create := local.journal_create
	if create && posix.mkdirat(local.root, name, {.IRUSR, .IWUSR, .IXUSR}) != .OK &&
	   posix.errno() != .EEXIST {return false}
	local.journal = posix.openat(local.root, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if local.journal < 0 {return false}
	local.journal_open = true
	if !intents.private_directory(local.journal) || !journal_key(local, create) ||
	   create && posix.fsync(local.root) != .OK {return false}
	host.effects.dir = local.journal
	return true
}

@(private)
journal_key :: proc(local: ^Local, create: bool) -> bool {
	leaf :: cstring("signing-v1.key")
	if intents.read(local.journal, leaf, local.key[:]) {return local.key != {}}
	if !create {return false}
	crypto.rand_bytes(local.key[:])
	if local.key == {} {return false}
	switch intents.create_once(local.journal, leaf, local.key[:]) {
	case .Durable: return true
	case .Exists: return intents.read(local.journal, leaf, local.key[:]) && local.key != {}
	case .Uncertain: return false
	}
	return false
}

@(private)
local_now :: proc(_: rawptr) -> i64 {return time.to_unix_seconds(time.now())}

@(private)
local_active :: proc(user: rawptr) -> bool {
	l := (^Local)(user)
	return !transport.cancelled(l.cancel) && (l.gate.active == nil || l.gate.active(l.gate.ctx))
}

@(private)
local_live :: proc(user: rawptr) -> bool {
	l := (^Local)(user)
	return local_active(user) && (l.gate.live == nil || l.gate.live(l.gate.ctx))
}

// Only a single private leaf at the anchored app root is accepted. The
// account command owns and wipes the exact allocated size of each input.
@(private)
read_private :: proc(local: ^Local, name: string, maximum: int, allocator: mem.Allocator) -> ([]byte, bool) {
	if !spec.file_valid({path = name}, u64(maximum)) || strings.contains(name, "/") {return nil, false}
	leaf, err := strings.clone_to_cstring(name, allocator)
	if err != nil {return nil, false}
	defer delete(leaf, allocator)
	fd := posix.openat(local.root, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, false}
	st: posix.stat_t
	valid := posix.fstat(fd, &st) == .OK && st.st_size > 0 && st.st_size <= posix.off_t(maximum)
	bytes: []byte
	if valid {bytes, err = make([]byte, int(st.st_size), allocator)}
	valid = valid && err == nil && intents.read_open(fd, bytes)
	closed := posix.close(fd) == .OK
	if !valid || !closed {
		if len(bytes) != 0 {mem.zero_explicit(raw_data(bytes), len(bytes))}
		delete(bytes, allocator)
		return nil, false
	}
	return bytes, true
}

run_auth_local :: proc(local: ^Local, request: Auth_Request, say: proc(rawptr, string),
                       out: []byte) -> (int, int) {
	local.request = request
	local.google_env.say = say
	return sa.run_auth(&local.accounts, .YouTube, local.request.args[:request.count], out, private_login, local)
}

@(private)
private_login :: proc(user: rawptr, profile: sa.Profile, alias: string) -> auth.Status {
	local := (^Local)(user)
	req := &local.request
	a := context.allocator
	policy_bytes, read := read_private(local, req.policy, sa.POLICY_BYTES, a)
	if !read {return .Invalid}
	defer delete(policy_bytes, a)
	policy, decoded := sa.policy_decode(string(policy_bytes), local.accounts.owner, catalog, a)
	defer sa.policy_destroy(&policy, a)
	if decoded != .Ok || policy.profile != profile || policy.account != alias {return .Invalid}
	config: google.Client_Config
	defer google.client_destroy(&config)
	if req.oauth_file != "" {
		data, opened := read_private(local, req.oauth_file, 64*1024, a)
		if !opened {return .Invalid}
		defer {
			mem.zero_explicit(raw_data(data), len(data))
			delete(data, a)
		}
		if google.client_parse(data, &config) != .None || config.client_id != policy.client {return .Invalid}
	}
	path, direct := req.access_file, true
	if path == "" {path, direct = req.json_file, false}
	if path == "" {path = req.saved_file}
	if path == "" {
		if google.social_sign_in(&local.google_env, &local.accounts, policy, &config, req.timeout) == .Ok {return .Ok}
		return .Login_Required
	}
	data, opened := read_private(local, path, 1024*1024, a)
	if !opened {return .Invalid}
	defer {
		mem.zero_explicit(raw_data(data), len(data))
		delete(data, a)
	}
	if direct {
		return import_login(&local.accounts, policy, strings.trim_space(string(data)), "", "", req.expires, config.client_private, a)
	}
	return import_login(&local.accounts, policy, "", string(data), "", req.expires, config.client_private, a)
}
