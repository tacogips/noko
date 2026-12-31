#+build darwin
package main

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import private_file "../../connectors/documentocr/policy"
import ga "../../connectors/googleanalytics"
import spec "../../connectors/googleanalytics/spec"
import google "../../connectors/google"
import store "../../connectors/intentstore"
import secret "../../connectors/secret"
import effects "../../connectors/soceffects"
import social "../../connectors/socialauth"
import transport "../../connectors/transport"

@(private)
GOOGLEANALYTICS_GRAPHQL_HELP :: `graphql schema --role reader|writer|admin
graphql query DOCUMENT [--variables JSON] --role ROLE --account ALIAS --grant FIRST_ROOT
graphql query-file PATH --read-grant PATH [--variables-file PATH --read-grant PATH] --role ROLE --account ALIAS --grant FIRST_ROOT
Grant each other distinct root with --related-grant OP@ALIAS. Mutations require preview and confirmation.
`

@(private)
googleanalytics_help :: proc(argv: []string) -> (int, bool) {
	if len(argv) != 3 do return 2, true
	switch argv[1] {
	case "auth": return help_write(social.Auth_Help + "Use login --import to import a private, owner-approved credential file.\n"), true
	case "graphql": return help_write(GOOGLEANALYTICS_GRAPHQL_HELP), true
	case "catalog", "health", "scopes", "version":
		return help_write("Local Google Analytics inspection. Use scopes --role ROLE to list the required grant scopes.\n"), true
	}
	return 2, true
}

@(private)
googleanalytics_role :: proc(value: string) -> spec.Role {
	switch value {
	case "reader": return .Reader
	case "writer": return .Writer
	case "admin": return .Admin
	}
	return .Invalid
}

@(private)
Google_Analytics_Host :: struct {
	home: string,
	app, journal: posix.FD,
	credentials: auth.Store,
	key: effects.Digest,
	owner: [96]u8,
	env: social.Env,
	google_env: google.Env,
	oauth: transport.Client,
	peer: google.Social_Provider,
	host: ga.Host,
	dispatch_ctx: rawptr,
	dispatch_live, dispatch_active: proc(rawptr) -> bool,
	import_credential: bool,
}

@(private)
googleanalytics_oauth_hosts := [1]string{"oauth2.googleapis.com"}

@(private)
googleanalytics_cancel: transport.Cancel

@(private)
googleanalytics_signal :: proc "c" (_: posix.Signal) {
	context = runtime.default_context()
	transport.cancel(&googleanalytics_cancel)
}

@(private)
googleanalytics_active :: proc(user: rawptr) -> bool {
	h := (^Google_Analytics_Host)(user)
	return h != nil && !transport.cancelled(&googleanalytics_cancel) &&
	       (h.dispatch_active == nil || h.dispatch_active(h.dispatch_ctx))
}

@(private)
googleanalytics_alive :: proc(user: rawptr) -> bool {
	h := (^Google_Analytics_Host)(user)
	if h == nil || !googleanalytics_active(h) || !store.private_directory(h.app) do return false
	if h.dispatch_live != nil && !h.dispatch_live(h.dispatch_ctx) do return false
	fd, opened := approot.open(h.home, .App, false)
	if opened != .Ready do return false
	current, held: posix.stat_t
	same := posix.fstat(posix.FD(fd), &current) == .OK && posix.fstat(h.app, &held) == .OK &&
	        current.st_dev == held.st_dev && current.st_ino == held.st_ino
	if same && h.journal >= 0 {
		journal, named: posix.stat_t
		same = posix.fstat(h.journal, &journal) == .OK && posix.fstatat(h.app, "googleanalytics", &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		       journal.st_dev == named.st_dev && journal.st_ino == named.st_ino
	}
	return posix.close(posix.FD(fd)) == .OK && same
}

@(private)
googleanalytics_now :: proc(_: rawptr) -> i64 {
	return time.time_to_unix(time.now())
}

@(private)
googleanalytics_open :: proc(h: ^Google_Analytics_Host, a: mem.Allocator, credentials_create, journal_create, journal_needed: bool,
                             deadline: time.Tick) -> bool {
	if h == nil do return false
	h.app, h.journal = -1, -1
	h.home = os.get_env("HOME", a)
	app, opened := approot.open(h.home, .App, credentials_create)
	if opened != .Ready do return false
	h.app = posix.FD(app)
	owner, valid := private_file.owner_at(h.app)
	if !valid do return false
	owner_text := fmt.bprintf(h.owner[:], "%d:%d:%d", owner.uid, owner.device, owner.inode)
	buf: [approot.MAX_PATH]u8
	root, found := approot.locate(h.home, .App, buf[:])
	if !found do return false
	path, err := strings.concatenate({root, "/credentials"}, a)
	if err != nil do return false
	credentials, status := auth.open(path, credentials_create)
	if status != .Ok do return false
	h.credentials = credentials
	if journal_needed {
		if journal_create {
			if created := posix.mkdirat(h.app, "googleanalytics", transmute(posix.mode_t)u16(0o700));
			   created != .OK && posix.errno() != .EEXIST {return false}
			if posix.fsync(h.app) != .OK do return false
		}
		h.journal = posix.openat(h.app, "googleanalytics", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
		if !store.private_directory(h.journal) do return false
		if !store.read(h.journal, "key", h.key[:]) {
			if !journal_create do return false
			key: effects.Digest
			defer mem.zero_explicit(&key, size_of(key))
			crypto.rand_bytes(key[:])
			if key == {} do return false
			_ = store.create_once(h.journal, "key", key[:])
			if !store.read(h.journal, "key", h.key[:]) do return false
		}
		if h.key == {} do return false
	}
	h.env = {
		store = &h.credentials, owner = owner_text, catalog = ga.catalog, scopes_allow = ga.scopes_allow, now = googleanalytics_now,
		gate = {h, googleanalytics_alive, googleanalytics_active, deadline},
	}
	if transport.client_open(&h.oauth, {hosts = googleanalytics_oauth_hosts[:]}, context.allocator) != .None do return false
	h.google_env = {store = &h.credentials, client = &h.oauth, cancel = &googleanalytics_cancel, now = googleanalytics_now}
	h.peer = {&h.google_env, &h.env.gate}
	h.env.provider = google.social_provider(&h.peer)
	h.host = {
		auth = &h.env, execution = {user = h, dir = h.journal, key = &h.key, cancel = &googleanalytics_cancel,
			deadline = deadline, live = googleanalytics_alive, wall_seconds = googleanalytics_now},
	}
	return true
}

@(private)
googleanalytics_close :: proc(h: ^Google_Analytics_Host) -> bool {
	transport.client_close(&h.oauth)
	cred := !h.credentials.open || posix.close(posix.FD(h.credentials.dir)) == .OK
	journal := h.journal < 0 || posix.close(h.journal) == .OK
	app := h.app < 0 || posix.close(h.app) == .OK
	mem.zero_explicit(&h.key, size_of(h.key))
	return cred && journal && app
}

@(private)
googleanalytics_login :: proc(ctx: rawptr, profile: social.Profile, account: string) -> auth.Status {
	h := (^Google_Analytics_Host)(ctx)
	if h == nil || !auth.valid_name(account) do return .Invalid
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	root_buffer: [approot.MAX_PATH]u8
	root, located := approot.locate(h.home, .App, root_buffer[:])
	owner, owned := private_file.owner_at(h.app)
	if !located || !owned do return .Unsafe
	policy_path, policy_error := strings.concatenate({root, "/googleanalytics-auth-", account, ".policy"}, a)
	client_path, client_error := strings.concatenate({root, "/google-client.json"}, a)
	if policy_error != nil || client_error != nil do return .Invalid
	policy_bytes, _, read_policy := private_file.read_file(policy_path, social.POLICY_BYTES, a, root, owner)
	if !read_policy do return .Unsafe
	policy, decoded := social.policy_decode(string(policy_bytes), h.env.owner, ga.catalog, a)
	defer social.policy_destroy(&policy, a)
	if decoded != .Ok || policy.profile != profile || policy.account != account do return .Conflict
	raw_client, _, read_client := private_file.read_file(client_path, google.MAX_CLIENT_FILE, a, root, owner)
	if !read_client do return .Unsafe
	defer mem.zero_explicit(raw_data(raw_client), len(raw_client))
	config: google.Client_Config
	defer google.client_destroy(&config)
	if google.client_parse(raw_client, &config) != .None do return .Invalid
	if h.import_credential do return googleanalytics_import(h, policy, &config, root, owner, a)
	h.google_env.say = proc(_: rawptr, line: string) {
		_ = service_error(line, 0)
		_ = service_error("\n", 0)
	}
	if google.social_sign_in(&h.google_env, &h.env, policy, &config) != .Ok do return .Login_Required
	return .Ok
}

@(private)
googleanalytics_run :: proc(argv: []string) -> (int, bool) {
	if len(argv) < 2 do return 2, true
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	switch argv[1] {
	case "catalog":
		if len(argv) != 2 do return 2, true
		for i in 1..=spec.ROW_COUNT {
			row := spec.get(spec.ID(i))
			if row.supported {
				if help_write(row.name) != 0 || help_write("\n") != 0 do return 1, true
			}
		}
		return 0, true
	case "health":
		if len(argv) != 2 do return 2, true
		return help_write("Google Analytics local catalog available. Remote health requires an authorized provider operation.\n"), true
	case "version":
		if len(argv) != 2 do return 2, true
		return help_write("Google Analytics native schema 1\n"), true
	case "scopes":
		if len(argv) != 4 || argv[2] != "--role" do return 2, true
		role := googleanalytics_role(argv[3])
		if role == .Invalid do return 2, true
		if help_write(social.profile_info(ga.profile(role)).scopes) != 0 do return 1, true
		return help_write("\n"), true
	case "auth":
		return googleanalytics_auth(argv[2:], a), true
	case "graphql":
		return googleanalytics_graphql(argv[2:], a), true
	}
	cmd, valid := ga.parse(argv[1:], a)
	if !valid do return service_error("noko: Google Analytics usage or exact grant refused\n", 2), true
	if cmd.mode == .Saved_Preview do return googleanalytics_saved_preview(cmd), true
	if cmd.mode != .Status && !ga.preflight(cmd, a) do return service_error("noko: Google Analytics arguments refused\n", 2), true
	return googleanalytics_direct(cmd, a), true
}

@(private)
googleanalytics_direct :: proc(cmd: ga.Command, a: mem.Allocator) -> int {
	out, error := make([]u8, spec.MAX_REPLY, a)
	if error != nil do return 1
	posix.signal(.SIGINT, googleanalytics_signal)
	posix.signal(.SIGTERM, googleanalytics_signal)
	h: Google_Analytics_Host
	opened := googleanalytics_open(&h, a, false, cmd.mode == .Plan, cmd.mode != .Read,
		time.tick_add(time.tick_now(), 30*time.Second))
	code := 3
	result: effects.Outcome
	if opened do code, result = ga.run(&h.host, cmd, {}, {}, out, context.allocator)
	if !googleanalytics_close(&h) do return 1
	if result.written != 0 {
		if help_write(string(out[:result.written])) != 0 do return 1
	} else if code != 0 {
		return service_error("noko: Google Analytics operation failed or was refused\n", code)
	}
	return code
}

@(private)
googleanalytics_auth :: proc(args: []string, a: mem.Allocator) -> int {
	filtered: [5]string
	n_args := 0
	import_token := false
	for arg in args {
		if arg == "--import" {
			if import_token do return 2
			import_token = true
			continue
		}
		if n_args == len(filtered) do return 2
		filtered[n_args] = arg
		n_args += 1
	}
	cmd, ok := social.parse_auth(.Google_Analytics, filtered[:n_args])
	if !ok || (import_token && cmd.verb != .Login) do return 2
	if cmd.verb == .Help do return help_write(social.Auth_Help)
	posix.signal(.SIGINT, googleanalytics_signal)
	posix.signal(.SIGTERM, googleanalytics_signal)
	h := Google_Analytics_Host{import_credential = import_token}
	opened := googleanalytics_open(&h, a, cmd.verb == .Login, false, false,
		time.tick_add(time.tick_now(), 300*time.Second))
	code := 2
	n := 0
	out: [256]u8
	if opened do code, n = social.run_auth(&h.env, .Google_Analytics, filtered[:n_args], out[:], googleanalytics_login, &h)
	if !googleanalytics_close(&h) do return 1
	if n != 0 && help_write(string(out[:n])) != 0 do return 1
	return code
}

@(init)
@(private)
googleanalytics_cli_register :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, googleanalytics_help, googleanalytics_run})
}

@(private)
googleanalytics_import :: proc(h: ^Google_Analytics_Host, policy: social.Policy, config: ^google.Client_Config,
                                root: string, owner: private_file.Owner, a: mem.Allocator) -> auth.Status {
	if policy.client != config.client_id do return .Conflict
	path, err := strings.concatenate({root, "/googleanalytics-token-", policy.account, ".json"}, a)
	if err != nil do return .Invalid
	raw, _, read := private_file.read_file(path, 32*1024, a, root, owner)
	if !read do return .Unsafe
	defer mem.zero_explicit(raw_data(raw), len(raw))
	node, decoded := effects.decode_json(string(raw), effects.json_bounds(32*1024), a)
	if decoded != .Valid || node.kind != .Object do return .Invalid
	grant := auth.Grant{
		subject = policy.subject, client_id = policy.client, client_private = config.client_private,
		scopes = policy.scopes,
	}
	defer {
		secret.destroy(&grant.access)
		secret.destroy(&grant.refresh_key)
	}
	for key, i in node.keys {
		item := node.items[i]
		switch key {
		case "expiresAt":
			if item.kind != .Number do return .Invalid
			value, valid := strconv.parse_i64(item.text)
			if !valid || value <= googleanalytics_now(nil) do return .Invalid
			grant.expires_at = value
		case "accessToken", "refreshToken":
			if item.kind != .String || len(item.text) > social.POLICY_BYTES || !secret.visible(item.text) do return .Invalid
			token, ok := secret.make_secret(item.text)
			mem.zero_explicit(raw_data(transmute([]u8)item.text), len(item.text))
			if !ok do return .Invalid
			if key == "accessToken" {
				grant.access = token
			} else {
				grant.refresh_key = token
			}
		case: return .Invalid
		}
	}
	if grant.access == nil || grant.expires_at == 0 do return .Invalid
	current, observed := social.observe(&h.env, policy.profile, policy.account)
	defer auth.summary_destroy(&current)
	if observed != .Ok && observed != .Absent do return observed
	_, saved := social.login(&h.env, policy, grant, {current.state, current.generation, current.login})
	return saved
}
