package googlemarketing

import "core:crypto"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../approot"
import auth "../auth"
import google "../google"
import intent "../intentstore"
import secret "../secret"
import soc "../socialauth"
import transport "../transport"

// All pointers into Native_Host point to caller-owned storage. Open into a
// stable local variable and close after the synchronous command returns.
Native_Host :: struct {
	host: Host,
	app, journal: posix.FD,
	home: string,
	store: auth.Store,
	store_open: bool,
	key: [32]u8,
	accounts: soc.Env,
	google_env: google.Env,
	client: transport.Client,
	client_open: bool,
	provider: google.Social_Provider,
	auxiliary_policy: ^soc.Policy,
	auxiliary_secret: secret.Secret,
}

OWNER :: "local"

open_host :: proc(h: ^Native_Host, home: string, create_accounts, want_journal, create_journal: bool,
                  gate: soc.Gate, cancel: ^transport.Cancel, a: mem.Allocator) -> bool {
	h^ = {app = -1, journal = -1}
	if !soc.gate_live(gate) {return false}
	root, status := approot.open(home, .App, create_accounts)
	if status != .Ready {return false}
	h.app, h.home = posix.FD(root), home
	if !intent.private_directory(h.app) {return false}
	root_path: [approot.MAX_PATH]u8
	app_path, located := approot.locate(home, .App, root_path[:])
	if !located {return false}
	path, alloc := strings.concatenate({app_path, "/credentials"}, a)
	if alloc != nil {return false}
	defer delete(path, a)
	store, opened := auth.open(path, create_accounts)
	if opened != .Ok {return false}
	h.store, h.store_open = store, true
	if want_journal && !open_journal(h, create_journal) {return false}

	h.accounts = {store = &h.store, owner = OWNER, catalog = catalog, scopes_allow = scopes_allow,
		now = wall, gate = gate}
	h.google_env = {store = &h.store, cancel = cancel, deadline = gate.deadline, now = wall, say = say}
	h.provider = {&h.google_env, &h.accounts.gate}
	h.accounts.provider = {h, verify, refresh}
	h.host = {&h.accounts, {
		user = h, dir = h.journal, key = &h.key, cancel = cancel, deadline = gate.deadline,
		live = native_live, wall_seconds = wall,
	}}
	return true
}

@(private)
open_journal :: proc(h: ^Native_Host, create: bool) -> bool {
	leaf: cstring = "googlemarketing"
	created := false
	h.journal = posix.openat(h.app, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if h.journal < 0 && create && posix.errno() == .ENOENT {
		created = posix.mkdirat(h.app, leaf, {.IRUSR, .IWUSR, .IXUSR}) == .OK
		if !created && posix.errno() != .EEXIST {return false}
		h.journal = posix.openat(h.app, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if !intent.private_directory(h.journal) {return false}
	if created {
		crypto.rand_bytes(h.key[:])
		if h.key == {} || intent.create_once(h.journal, "key", h.key[:]) != .Durable || posix.fsync(h.app) != .OK {return false}
	}
	return intent.read(h.journal, "key", h.key[:]) && h.key != {}
}

close_host :: proc(h: ^Native_Host) -> bool {
	if h.client_open {transport.client_close(&h.client)}
	if h.store_open {auth.close(&h.store)}
	ok := h.journal < 0 || posix.close(h.journal) == .OK
	if h.app >= 0 && posix.close(h.app) != .OK {ok = false}
	mem.zero_explicit(raw_data(h.key[:]), len(h.key))
	h^ = {app = -1, journal = -1}
	return ok
}

wall :: proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())}

@(private)
native_live :: proc(ctx: rawptr) -> bool {
	h := (^Native_Host)(ctx)
	if !soc.gate_live(h.accounts.gate) {return false}
	visible, status := approot.open(h.home, .App, false)
	if status != .Ready {return false}
	old, visible_stat: posix.stat_t
	pinned := posix.fstat(h.app, &old) == .OK && posix.fstat(posix.FD(visible), &visible_stat) == .OK &&
		old.st_dev == visible_stat.st_dev && old.st_ino == visible_stat.st_ino
	if posix.close(posix.FD(visible)) != .OK || !pinned {return false}
	if h.journal >= 0 {
		return posix.fstat(h.journal, &old) == .OK &&
			posix.fstatat(h.app, "googlemarketing", &visible_stat, {.SYMLINK_NOFOLLOW}) == .OK &&
			old.st_dev == visible_stat.st_dev && old.st_ino == visible_stat.st_ino
	}
	return true
}

@(private)
say :: proc(_: rawptr, line: string) {
	_ = intent.write_all(posix.FD(2), transmute([]u8)line)
	_ = intent.write_all(posix.FD(2), {'\n'})
}

@(private)
start_google :: proc(h: ^Native_Host) -> bool {
	if !h.client_open {
		h.client_open = transport.client_open(&h.client, {hosts = oauth_hosts[:]}, context.allocator) == .None
		if h.client_open {h.google_env.client = &h.client}
	}
	return h.client_open
}

@(private)
verify :: proc(ctx: rawptr, target: soc.Identity, kind: soc.Credential_Kind, token: secret.Secret, expiry: i64) -> bool {
	h := (^Native_Host)(ctx)
	if kind == .App_Secret {
		// Google does not expose developer-token introspection. This slot is
		// imported only by the owner through the checked private channel.
		// Its issuer, client and provider subject must later match the
		// independently verified OAuth binding before it can be sent.
		p := h.auxiliary_policy
		return p != nil && token == h.auxiliary_secret && expiry == 0 &&
			p.issuer == target.issuer && p.client == target.client && p.subject == target.subject &&
			target.scopes == "" && secret.visible(secret.expose(token))
	}
	if !start_google(h) {return false}
	provider := google.social_provider(&h.provider)
	return provider.verify(provider.ctx, target, kind, token, expiry)
}

@(private)
refresh :: proc(ctx: rawptr, old: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	h := (^Native_Host)(ctx)
	if !start_google(h) {return .Failed}
	provider := google.social_provider(&h.provider)
	return provider.refresh(provider.ctx, old, out)
}

// run_auth checks syntax before opening storage. This callback borrows FD 0
// from the caller. Only a regular, private owner file is accepted.
private_login :: proc(ctx: rawptr, profile_id: soc.Profile, alias: string) -> auth.Status {
	h := (^Native_Host)(ctx)
	fd := posix.FD(0)
	before, after: posix.stat_t
	if !intent.private_input_stat(fd, &before) || before.st_size < 1 || before.st_size > 96*1024 {return .Unsafe}
	data, err := make([]u8, int(before.st_size))
	if err != nil {return .Memory}
	defer {
		mem.zero_explicit(raw_data(data), len(data))
		delete(data)
	}
	if posix.lseek(fd, 0, .SET) != 0 || !intent.read_open(fd, data) || !intent.private_input_stat(fd, &after) ||
	   before.st_dev != after.st_dev || before.st_ino != after.st_ino ||
	   before.st_size != after.st_size || before.st_mtim != after.st_mtim || before.st_ctim != after.st_ctim {return .Unsafe}
	rest := string(data)
	version, valid := take_line(&rest)
	if !valid || version != "noko.google-marketing.login.v1" {return .Invalid}
	mode, _ := take_line(&rest)
	size, _ := take_line(&rest)
	n, sized := strconv.parse_int(size, 10)
	if !sized || !decimal_size(size) || n < 1 || n > soc.POLICY_BYTES || len(rest) <= n || rest[n] != '\n' {return .Invalid}
	policy, decoded := soc.policy_decode(rest[:n], h.accounts.owner, catalog)
	defer soc.policy_destroy(&policy)
	if decoded != .Ok {return decoded}
	if policy.profile != profile_id || policy.account != alias || policy.issuer != google.GOOGLE_SOCIAL_ISSUER {return .Conflict}
	rest = rest[n+1:]
	if mode == "pkce" {
		if policy.credential != .Bearer || !start_google(h) {return .Invalid}
		config: google.Client_Config
		if google.client_parse(transmute([]u8)rest, &config) != .None {return .Invalid}
		defer google.client_destroy(&config)
		if google.social_sign_in(&h.google_env, &h.accounts, policy, &config) != .Ok {return .Conflict}
		return .Ok
	}
	if mode != "import" {return .Invalid}
	expiry_text, _ := take_line(&rest)
	access_text, access_ok := take_line(&rest)
	refresh_text, refresh_ok := take_line(&rest)
	private_text, private_ok := take_line(&rest)
	if !access_ok || !refresh_ok || !private_ok || rest != "" || !decimal_size(expiry_text) {return .Invalid}
	expiry, parsed := strconv.parse_i64(expiry_text, 10)
	if !parsed {return .Invalid}
	grant := auth.Grant{subject = policy.subject, scopes = policy.scopes, client_id = policy.client, expires_at = expiry}
	defer secret.destroy(&grant.access)
	defer secret.destroy(&grant.refresh_key)
	defer secret.destroy(&grant.client_private)
	built: bool
	grant.access, built = secret.make_secret(access_text)
	if !built {return .Invalid}
	if refresh_text != "" {
		grant.refresh_key, built = secret.make_secret(refresh_text)
		if !built {return .Invalid}
	}
	if private_text != "" {
		grant.client_private, built = secret.make_secret(private_text)
		if !built {return .Invalid}
	}
	seen, observed := soc.observe(&h.accounts, profile_id, alias)
	defer auth.summary_destroy(&seen)
	if observed != .Ok && observed != .Absent {return observed}
	h.auxiliary_policy, h.auxiliary_secret = &policy, grant.access
	defer {h.auxiliary_policy, h.auxiliary_secret = nil, nil}
	_, stored := soc.login(&h.accounts, policy, grant, {seen.state, seen.generation, seen.login})
	return stored
}

@(private)
decimal_size :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > 19 || (len(text) > 1 && text[0] == '0') {return false}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return false}
	}
	return true
}

@(private)
take_line :: proc(rest: ^string) -> (string, bool) {
	part, newline, tail := strings.partition(rest^, "\n")
	if newline == "" {return "", false}
	rest^ = tail
	return part, true
}

@(private)
oauth_hosts := [?]string{"oauth2.googleapis.com"}
