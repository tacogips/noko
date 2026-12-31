// Offline, external consumer of the X reader API. The peer is reachable
// only through the project Test_Setup for this fixed provider authority.
package reader_probe

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../auth"
import sa "../../socialauth"
import secret "../../secret"
import soc "../../soceffects"
import transport "../../transport"
import x ".."
import spec "../spec"

die :: proc(message: string) -> ! {
	fmt.eprintln(message)
	os.exit(1)
}

now :: proc(_: rawptr) -> i64 {return 1000}
live :: proc(_: rawptr) -> bool {return true}

READER_SCOPES :: "tweet.read users.read"

verify :: proc(_: rawptr, expected: sa.Identity, kind: sa.Credential_Kind, token: secret.Secret, expiry: i64) -> bool {
	return expected.issuer == "https://api.x.com" && expected.subject == "9" &&
		expected.client == "reader-probe" && expected.scopes == READER_SCOPES &&
		kind == .Bearer && secret.expose(token) == "synthetic-reader" && expiry == 2000
}

setup :: proc(env: ^sa.Env) -> auth.Status {
	token, made := secret.make_secret("synthetic-reader")
	if !made {return .Memory}
	defer secret.destroy(&token)
	// The policy codec requires canonical name order, independent of operation ID.
	rights := [?]sa.Right{
		{1, "account_me"}, {4, "following_timeline"}, {2, "posts"}, {3, "search_posts"},
		{16, "stream.sample"}, {17, "stream.filtered"},
	}
	// Empty for the coordinate-free operations, then the exact posts (42,43)
	// and search ("a b") selectors in lexicographic order.
	targets := [?]string{
		"",
		"sha256:5b0a9e9ab6b109b945b33062ff14859156b257b381dba952c0a27fea51581d53",
		"sha256:cdddbda7e87e6b740caba30e04c06455d734673d4cdbecc4ee96db697b973a56",
	}
	// The two-event sample needs 5*(2+1) requests. Finite reads request 30 seconds.
	policy := sa.Policy{version = sa.POLICY_VERSION, profile = .X_Reader, origin = .X, credential = .Bearer, account = "xr",
		owner = "local", issuer = "https://api.x.com", subject = "9", client = "reader-probe", scopes = READER_SCOPES,
		rights = rights[:], targets = targets[:], roots = {""},
		limits = {response_bytes = 1024*1024*1024, requests = 15, seconds = 30}}
	_, status := sa.login(env, policy, {subject = "9", scopes = READER_SCOPES, client_id = "reader-probe",
		access = token, expires_at = 2000}, {})
	return status
}

fixture_env :: proc(store: ^auth.Store, deadline: time.Tick) -> sa.Env {
	return {store = store, owner = "local", catalog = x.account_catalog, scopes_allow = x.account_scopes_allow,
		now = now, gate = {live = live, active = live, deadline = deadline}, provider = {verify = verify}}
}

die_auth :: proc(stage: string, status: auth.Status) -> ! {
	fmt.eprintfln("fixture auth %s %d", stage, u8(status))
	os.exit(1)
}

stdin_bytes :: proc(a: mem.Allocator) -> ([]u8, bool) {
	storage, err := make([]u8, x.READER_SDK_BYTES+1, a)
	if err != nil {return nil, false}
	n := 0
	for n < len(storage) {
		tail := storage[n:]
		count := posix.read(0, raw_data(tail), uint(len(tail)))
		if count < 0 && posix.errno() == .EINTR {continue}
		if count < 0 || count > len(tail) {return nil, false}
		if count == 0 {return storage[:n], true}
		n += int(count)
	}
	return nil, false
}

emit :: proc(user: rawptr, selected: string) -> bool {
	if user != nil {return false}
	fmt.println(selected)
	return true
}

main :: proc() {
	if len(os.args) < 5 {die("expected private directory, CA, peer port and fixture command")}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	path, path_error := strings.clone_to_cstring(os.args[1], a)
	if path_error != nil {die("fixture directory path")}
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {die("fixture directory")}
	defer if posix.close(dir) != .OK {die("close fixture directory")}

	launch: soc.Digest = {0 = 5}
	args := os.args[4:]
	saved, closed, cancelling := args[0] == "saved", args[0] == "closed", args[0] == "cancel"
	if saved || closed || cancelling {args = args[1:]}
	if len(args) == 0 {die("fixture command")}
	is_setup := args[0] == "setup"
	parsed: x.Reader_Invocation
	if !is_setup {
		input: []u8
		if args[0] == "sdk-query" {
			valid: bool
			input, valid = stdin_bytes(a)
			if !valid {die("read bounded fixture input")}
		}
		valid: bool
		parsed, valid = x.reader_parse(args, input, a)
		if !valid {
			fmt.println("2 Invalid")
			return
		}
	}
	account_path, joined := strings.concatenate({os.args[1], "/credentials"}, a)
	if joined != nil {die("join fixture credentials")}
	account, opened := auth.open(account_path, is_setup)
	if opened != .Ok {die_auth("open", opened)}
	defer auth.close(&account)
	deadline := time.tick_add(time.tick_now(), 12*time.Second)
	env := fixture_env(&account, deadline)
	if is_setup {
		if status := setup(&env); status != .Ok {die_auth("login", status)}
		return
	}

	port, valid_port := strconv.parse_u64(os.args[3], 10)
	if !valid_port || port == 0 || port > u64(max(u16)) {die("fixture peer port")}
	ca, error := os.read_entire_file(os.args[2], a)
	if error != nil {die("fixture CA")}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	if cert_store.append_pem(&roots, ca) != nil {die("parse fixture CA")}
	grants := [1]transport.Test_Grant{{host = spec.ORIGIN, address = {127, 0, 0, 1}, port = u16(port)}}
	test_setup := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	cmd := parsed.command
	host := x.Environment{account = &env, origin = cmd.origin, credential = cmd.credential,
		effects = {dir = dir, test_transport = &test_setup, deadline = deadline, live = live, wall_seconds = now}}
	if spec.get(cmd.id).effect == .Stream {
		sentinel: bool
		sink_user := rawptr(&sentinel) if closed else nil
		code: int
		result: x.Stream_Result
		if saved {
			host.effects.user = &launch
			host.effects.authorize = proc(user: rawptr, request: soc.Authorization) -> bool {
				return request.launch == (cast(^soc.Digest)user)^ && request.access.operation == u16(spec.ID.stream_filtered)
			}
			invocation := x.Invocation{sink = {sink_user, emit}, deadline = deadline}
			host.invocation = &invocation
			code, result = x.reader_stream_saved(&host, cmd, launch, a)
		} else {
			cancel: transport.Cancel
			if cancelling {
				host.effects.cancel = &cancel
				code, result = x.stream(&host, cmd, &cancel, proc(user: rawptr, selected: string) -> bool {
					fmt.println(selected)
					transport.cancel(cast(^transport.Cancel)user)
					return true
				}, a)
			} else {
				code, result = x.stream(&host, cmd, sink_user, emit, a)
			}
		}
		fmt.println(code, result.count, result.reason)
		return
	}
	out: [16*1024]u8
	code, result := x.reader_execute_invocation(&host, parsed, out[:], a)
	fmt.println(code, result.category)
	if result.written > 0 {fmt.println(string(out[:result.written]))}
}
