#+test
package x

import "core:crypto/ed25519"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../auth"
import journal "../intentstore"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import "spec"

@(private = "file")
account_fixture_submit :: proc(t: ^testing.T, env: ^sa.Env, root: posix.FD, args: []string,
                               policy: string, access, refresh: secret.Secret, proof: Account_Proof,
                               expected_output := "", uppercase_signature := false) -> int {
	// The account packet uses lowercase hex, unlike X URL percent escapes.
	alphabet := "0123456789ABCDEF" if uppercase_signature else "0123456789abcdef"
	sig: [128]u8
	for byte, i in proof.signature {
		sig[2*i], sig[2*i+1] = alphabet[byte >> 4], alphabet[byte & 15]
	}
	data: [4096]u8
	packet := fmt.bprintf(data[:], "{{\"policy\":\"%s\",\"access-token\":\"%s\",\"refresh-token\":\"%s\",\"expires-at\":\"%d\",\"valid-until\":\"%d\",\"signature\":\"%s\"}}",
		policy, secret.expose(access), secret.expose(refresh), proof.expires_at, proof.valid_until, string(sig[:]))
	pipes: [2]posix.FD
	if !testing.expect(t, posix.pipe(&pipes) == .OK) {return -1}
	defer testing.expect(t, posix.close(pipes[0]) == .OK)
	written := journal.write_all(pipes[1], transmute([]u8)packet)
	closed := posix.close(pipes[1]) == .OK
	if !testing.expect(t, written && closed) {return -1}
	out: [256]u8
	code, n := account_auth_at(env, args, root, pipes[0], out[:], context.allocator)
	testing.expect(t, n > 0 && !strings.contains(string(out[:n]), "synthetic-token"))
	if expected_output != "" {testing.expect_value(t, string(out[:n]), expected_output)}
	return code
}

@(test)
x_account_private_login_requires_authorization :: proc(t: ^testing.T) {
	args := [?]string{"login", "--role", "writer", "--account", "fixture"}
	out: [256]u8
	env := sa.Env{
		gate = {live = proc(_: rawptr) -> bool {return false}, active = proc(_: rawptr) -> bool {return true},
			deadline = time.tick_add(time.tick_now(), 30*time.Second)},
	}
	code, n := account_auth_at(&env, args[:], -1, -1, out[:], context.allocator)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, string(out[:n]), "authorization required\n")
}

@(test)
x_account_private_login_refresh_and_revoke :: proc(t: ^testing.T) {
	parent, found := os.lookup_env_alloc("TMPDIR", context.allocator)
	defer delete(parent)
	if !testing.expect(t, found && len(parent) > 0 && parent[0] == '/') {return}
	path, made := os.make_directory_temp(parent, "x-account-*", context.allocator)
	if !testing.expect(t, made == nil) {return}
	defer delete(path)
	defer testing.expect(t, os.remove_all(path) == nil)
	name, cloned := strings.clone_to_cstring(path, context.allocator)
	if !testing.expect(t, cloned == nil) {return}
	defer delete(name)
	dir := posix.open(name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	if !testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	store_path, joined := strings.concatenate({path, "/accounts"}, context.allocator)
	if !testing.expect(t, joined == nil) {return}
	defer delete(store_path)
	store, opened := auth.open(store_path, true)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&store)
	clock: i64 = 1000
	env := sa.Env{
		store = &store, owner = "fixture-owner", catalog = account_catalog, scopes_allow = account_scopes_allow,
		clock_ctx = &clock, now = proc(user: rawptr) -> i64 {return (^i64)(user)^},
		gate = {live = proc(_: rawptr) -> bool {return true}, active = proc(_: rawptr) -> bool {return true},
			deadline = time.tick_add(time.tick_now(), 30*time.Second)},
	}
	right := sa.Right{sa.Operation(spec.ID.create_post), "create_post"}
	p := sa.Policy{
		version = sa.POLICY_VERSION, profile = .X_Writer, origin = .X, credential = .Bearer,
		account = "fixture", owner = env.owner, issuer = "https://api.x.com", subject = "9",
		client = "fixture-client", scopes = "tweet.read tweet.write users.read",
		rights = {right}, targets = {""}, roots = {""}, limits = {128, 128, 0, 1, 5},
	}
	canonical, encoded := sa.policy_encode(p, env.catalog)
	if !testing.expect_value(t, encoded, auth.Status.Ok) {return}
	defer delete(canonical)
	key: ed25519.Private_Key
	defer ed25519.private_key_clear(&key)
	seed := [32]u8{0 = 89}
	if !testing.expect(t, ed25519.private_key_set_bytes(&key, seed[:])) {return}
	pin: Account_Pin
	ed25519.private_key_public_bytes(&key, pin[:])
	if !testing.expect_value(t, journal.create_once(dir, "x-attester.pub", pin[:]), journal.Publication.Durable) {return}
	one, copied := secret.make_secret("synthetic-token-one")
	if !testing.expect(t, copied) {return}
	defer secret.destroy(&one)
	two, copied_two := secret.make_secret("synthetic-token-two")
	if !testing.expect(t, copied_two) {return}
	defer secret.destroy(&two)
	refresh, copied_refresh := secret.make_secret("synthetic-rotation")
	if !testing.expect(t, copied_refresh) {return}
	defer secret.destroy(&refresh)

	login := [?]string{"login", "--role", "writer", "--account", "fixture"}
	rotate := [?]string{"refresh", "--role", "writer", "--account", "fixture"}
	logout := [?]string{"logout", "--role", "writer", "--account", "fixture"}
	proof := Account_Proof{expires_at = 1300, valid_until = 1150}
	seal := account_attestation_digest(.Login, canonical, {}, one, refresh, proof)
	ed25519.sign(&key, seal[:], proof.signature[:])
	testing.expect_value(t, account_fixture_submit(t, &env, -1, login[:], canonical, one, refresh, proof,
	                                               "private X verifier unavailable\n"), 1)
	refused_output: [256]u8
	refused_code, refused_n := account_auth_at(&env, login[:], dir, dir, refused_output[:], context.allocator)
	testing.expect_value(t, refused_code, 2)
	testing.expect_value(t, string(refused_output[:refused_n]), "private X input required\n")
	testing.expect_value(t, account_fixture_submit(t, &env, dir, login[:], canonical, one, refresh, proof,
	                                               "invalid\n", uppercase_signature = true), 2)
	testing.expect_value(t, account_fixture_submit(t, &env, dir, login[:], canonical, two, refresh, proof, "conflict\n"), 1)
	absent, rejected := sa.observe(&env, .X_Writer, "fixture")
	defer auth.summary_destroy(&absent)
	testing.expect_value(t, rejected, auth.Status.Absent)
	if !testing.expect_value(t, account_fixture_submit(t, &env, dir, login[:], canonical, one, refresh, proof,
	                                                   "ok\n"), 0) {return}
	before, observed := sa.observe(&env, .X_Writer, "fixture")
	defer auth.summary_destroy(&before)
	if !testing.expect_value(t, observed, auth.Status.Ok) {return}
	testing.expect_value(t, account_fixture_submit(t, &env, dir, login[:], canonical, one, refresh, proof), 1)
	bound, bound_status := sa.bind(&env, {.X_Writer, .X, .Bearer, "fixture", right, right, "", "", {128, 128, 0, 1, 5}})
	if !testing.expect_value(t, bound_status, auth.Status.Ok) {return}
	defer sa.binding_destroy(&bound)

	clock = 1310
	proof = {expires_at = 1900, valid_until = 1450}
	seal = account_attestation_digest(.Refresh, canonical, {before.state, before.generation, before.login}, two, refresh, proof)
	ed25519.sign(&key, seal[:], proof.signature[:])
	expired := proof
	expired.valid_until = clock
	testing.expect_value(t, account_fixture_submit(t, &env, dir, rotate[:], canonical, two, refresh, expired), 1)
	if !testing.expect_value(t, account_fixture_submit(t, &env, dir, rotate[:], canonical, two, refresh, proof), 0) {return}
	after, refreshed := sa.observe(&env, .X_Writer, "fixture")
	defer auth.summary_destroy(&after)
	testing.expect_value(t, refreshed, auth.Status.Ok)
	testing.expect(t, after.login == before.login && after.generation == before.generation+1 && after.expires_at == 1900)
	testing.expect_value(t, sa.revalidate(&env, &bound), auth.Status.Conflict)
	testing.expect_value(t, account_fixture_submit(t, &env, dir, rotate[:], canonical, two, refresh, proof), 1)
	out: [128]u8
	code, _ := account_auth_at(&env, logout[:], -1, -1, out[:], context.allocator)
	testing.expect_value(t, code, 0)
	revoked, status := sa.observe(&env, .X_Writer, "fixture")
	defer auth.summary_destroy(&revoked)
	testing.expect_value(t, status, auth.Status.Ok)
	testing.expect_value(t, revoked.state, auth.State.Revoked)
	testing.expect_value(t, account_fixture_submit(t, &env, dir, rotate[:], canonical, two, refresh, proof), 1)
}

@(test)
x_account_upload_audience_requires_exact_oauth1_phase :: proc(t: ^testing.T) {
	testing.expect(t, !soc.host_allowed(.X, soc.X_LEGACY_UPLOAD_HOST))
	initialize := sa.Right{77, "media.initialize"}
	testing.expect(t, account_upload_catalog(.X_Writer, .X_Legacy_Upload, initialize))
	testing.expect(t, !account_upload_catalog(.X_Reader, .X_Legacy_Upload, initialize))
	testing.expect(t, !account_upload_catalog(.X_Writer, .X_Legacy_Upload, {18, "create_post"}))
	testing.expect(t, !account_scope_requirements(.X_Writer, .X_Legacy_Upload, .Bearer, initialize,
	                                             "tweet.read tweet.write users.read"))
	bundle, copied := secret.make_secret("fixture-client:fixture-cs:fixture-token:fixture-ts")
	if !testing.expect(t, copied) {return}
	defer secret.destroy(&bundle)
	wire := soc.Wire{method = .GET, authority = soc.X_LEGACY_UPLOAD_HOST, x_upload = .Status,
		target = "/1.1/media/upload.json?command=STATUS&media_id=71", correlation = "71", limits = {body = 1024}}
	token, signed := sign_oauth1(&wire, bundle, 1000, context.allocator)
	if !testing.expect(t, signed) {return}
	defer secret.destroy(&token)
	testing.expect(t, secret.visible(secret.expose(token)))
	wire.credential = soc.Credential{wire.authority, "Authorization", "OAuth ", token}
	_, valid := soc.wire_digest(&wire)
	testing.expect(t, valid)
	wire.credential = soc.Credential{wire.authority, "Authorization", "Bearer ", token}
	_, unsafe := soc.wire_digest(&wire)
	testing.expect(t, !unsafe)
	wire.credential = nil
	wire.target = "/1.1/media/upload.json?command=STATUS&media_id=72"
	rejected, mismatched := sign_oauth1(&wire, bundle, 1000, context.allocator)
	defer secret.destroy(&rejected)
	testing.expect(t, !mismatched && rejected == nil)
}

@(test)
x_account_oauth1_signs_duplicates_form_plus_and_escaped_path :: proc(t: ^testing.T) {
	bundle, copied := secret.make_secret("fixture-client:fixture-cs:fixture-token:fixture-ts")
	if !testing.expect(t, copied) {return}
	defer secret.destroy(&bundle)
	wire := soc.Wire{
		method = .POST, authority = "api.twitter.com",
		target = "/2/fixture%2Fpath?duplicate=z&duplicate=a&plus=+&plus=%2B",
		headers = {{name = "Content-Type", value = "application/x-www-form-urlencoded"}},
		body = transmute([]u8)string("command=INIT&total_bytes=17&media_type=image%2Fpng&media_category=TweetImage"),
	}
	header, signed := oauth1_signed_header(&wire, bundle, 1000, "fixture-nonce", context.allocator)
	if !testing.expect(t, signed) {return}
	defer secret.destroy(&header)
	value := secret.expose(header)
	expected :: `oauth_consumer_key="fixture-client",oauth_nonce="fixture-nonce",` +
		`oauth_signature_method="HMAC-SHA1",oauth_timestamp="1000",oauth_token="fixture-token",` +
		`oauth_version="1.0",oauth_signature="FJvr0%2B7%2BjnUpbu3bQpGcm3IM2V0%3D"`
	testing.expect_value(t, value, expected)
	testing.expect(t, secret.visible(value))
	testing.expect(t, !strings.contains(value, "OAuth "))
	testing.expect(t, !strings.contains(value, "fixture-cs") && !strings.contains(value, "fixture-ts"))
	wire.target = "/2/fixture?oauth_%6Eonce=spoof"
	rejected, duplicate := oauth1_signed_header(&wire, bundle, 1000, "fixture-nonce", context.allocator)
	defer secret.destroy(&rejected)
	testing.expect(t, !duplicate && rejected == nil)
}

@(test)
x_account_oauth1_rejects_invalid_signing_inputs :: proc(t: ^testing.T) {
	bundle, copied := secret.make_secret("fixture-client:fixture-cs:fixture-token:fixture-ts")
	if !testing.expect(t, copied) {return}
	defer secret.destroy(&bundle)
	malformed, made := secret.make_secret("fixture-client:fixture-cs:fixture-token")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&malformed)
	valid := soc.Wire{method = .POST, authority = "api.twitter.com", target = "/2/tweets"}
	wrong_audience := valid
	wrong_audience.authority = "outside.example"
	sealed := valid
	sealed.sealed_target = bundle
	for fixture in ([?]struct {name: string, wire: ^soc.Wire, bundle: secret.Secret, clock: i64}{
		{"zero clock", &valid, bundle, 0},
		{"negative clock", &valid, bundle, -1},
		{"malformed bundle", &valid, malformed, 1000},
		{"wrong audience", &wrong_audience, bundle, 1000},
		{"sealed target", &sealed, bundle, 1000},
	}) {
		rejected, signed := sign_oauth1(fixture.wire, fixture.bundle, fixture.clock, context.allocator)
		defer secret.destroy(&rejected)
		testing.expect(t, !signed && rejected == nil, fixture.name)
	}
}
