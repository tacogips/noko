package socialauth_consumer

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import auth "../../odin/connectors/auth"
import secret "../../odin/connectors/secret"
import social "../../odin/connectors/socialauth"

Fixture :: struct {
	family: social.Family,
	profile: social.Profile,
	origin: social.Origin,
	service, subject, account, scopes: string,
	right: social.Right,
}

FIXTURES :: [8]Fixture {
	{.X, .X_Reader, .X, "x", "x:reader", "xr", "tweet.read users.read", {11, "account_me"}},
	{.YouTube, .YouTube_Reader, .YouTube, "google", "youtube:reader", "yr",
	 "https://www.googleapis.com/auth/youtube.readonly", {12, "videos"}},
	{.Threads, .Threads_Reader, .Threads, "thread", "thread:reader", "tr",
	 "threads_basic threads_keyword_search threads_location_tagging threads_manage_insights threads_manage_mentions threads_manage_replies threads_profile_discovery threads_read_replies", {13, "me"}},
	{.Instagram, .Instagram_Reader, .Instagram, "instagram", "instagram:reader", "ir",
	 "instagram_business_basic", {14, "media.list"}},
	{.TikTok_Business, .TikTok_Reader, .TikTok, "tiktok-business", "tiktok-business:reader", "br", "", {15, "campaigns.list"}},
	{.Google_Marketing, .Ads_Reader, .Google_Ads, "google", "google-marketing:google-ads:reader", "mr",
	 "https://www.googleapis.com/auth/adwords", {16, "google-ads.agency-search"}},
	{.Google_Analytics, .Analytics_Reader, .Analytics_Admin, "google", "google-analytics:reader", "ar",
	 "https://www.googleapis.com/auth/analytics.readonly https://www.googleapis.com/auth/tagmanager.readonly", {17, "ga_account"}},
	{.Meta_Marketing, .Meta_Reader, .Facebook, "meta-marketing", "meta-marketing:reader", "fr", "ads_read", {18, "ads.campaigns.list"}},
}

catalog :: proc(profile: social.Profile, origin: social.Origin, right: social.Right) -> bool {
	for row in FIXTURES {
		if row.profile == profile && row.origin == origin && row.right == right {return true}
	}
	return profile == .Ads_Writer && origin == .Google_Ads && right == social.Right{19, "google-ads.campaigns.create"}
}

policy_for :: proc(row: Fixture, rights: []social.Right, targets, roots: []string) -> social.Policy {
	return {
		version = 1, profile = row.profile, origin = row.origin, credential = .Bearer,
		account = row.account, owner = "private-owner", subject = "synthetic-subject", client = "synthetic-client",
		issuer = "https://accounts.google.com" if row.service == "google" else "synthetic-issuer",
		scopes = row.scopes, rights = rights, targets = targets, roots = roots,
		limits = {512, 1024, 4096, 2, 30},
	}
}

need_for :: proc(row: Fixture) -> social.Need {
	return {row.profile, row.origin, .Bearer, row.account, row.right, row.right,
	        "123", "/private/fixture", {512, 1024, 4096, 2, 30}}
}

Peer :: struct {
	live, active: bool,
	verify_calls, refresh_calls, live_calls, revoke_calls: int,
	wall: i64,
	policy: social.Policy,
	grant: auth.Grant,
	env: ^social.Env,
}

setup_env :: proc(env: ^social.Env, store: ^auth.Store, peer: ^Peer) {
	peer.live, peer.active, peer.wall = true, true, 1000
	peer.env = env
	env^ = {
		store = store,
		owner = "private-owner",
		catalog = catalog,
		scopes_allow = proc(profile: social.Profile, origin: social.Origin, credential: social.Credential_Kind,
		                    right: social.Right, scopes: string) -> bool {
			for row in FIXTURES {
				if row.profile == profile && row.origin == origin && row.right == right && row.scopes == scopes {
					return credential == .Bearer
				}
			}
			return false
		},
		clock_ctx = peer,
		now = proc(ctx: rawptr) -> i64 {return (^Peer)(ctx).wall},
		gate = {
			ctx = peer,
			deadline = time.tick_add(time.tick_now(), 120 * time.Second),
			live = proc(ctx: rawptr) -> bool {
				p := (^Peer)(ctx)
				p.live_calls += 1
				return p.live
			},
			active = proc(ctx: rawptr) -> bool {return (^Peer)(ctx).active},
		},
		provider = {peer, verify, renew},
	}
}

verify :: proc(ctx: rawptr, identity: social.Identity, kind: social.Credential_Kind, value: secret.Secret, expiry: i64) -> bool {
	p := (^Peer)(ctx)
	p.verify_calls += 1
	bytes := secret.expose(value)
	return identity == social.Identity{p.policy.issuer, p.policy.subject, p.policy.client, p.policy.scopes} &&
	       kind == .Bearer && (bytes == "synthetic-access" || bytes == "synthetic-renewed") &&
	       expiry > p.wall
}

renew :: proc(ctx: rawptr, grant: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	p := (^Peer)(ctx)
	p.refresh_calls += 1
	if secret.expose(grant.refresh_key) != "synthetic-refresh" {return .Rejected}
	new_access, ok := secret.make_secret("synthetic-renewed")
	if !ok {return .Failed}
	out^ = {new_access, nil, p.wall + 1000}
	return .Ok
}

revoke :: proc(ctx: rawptr, grant: ^auth.Grant) -> bool {
	p := (^Peer)(ctx)
	p.revoke_calls += 1
	return secret.expose(grant.access) == "synthetic-renewed"
}

private_login :: proc(ctx: rawptr, profile: social.Profile, account: string) -> auth.Status {
	p := (^Peer)(ctx)
	if profile != p.policy.profile || account != p.policy.account {return .Invalid}
	current, st := social.observe(p.env, profile, account)
	defer auth.summary_destroy(&current)
	if st != .Absent && st != .Ok {return st}
	_, saved := social.login(p.env, p.policy, p.grant, {current.state, current.generation, current.login})
	return saved
}

private_root :: proc(t: ^testing.T) -> (string, bool) {
	cwd, cwd_err := os.get_working_directory(context.allocator)
	if !testing.expect(t, cwd_err == nil, "private test working directory") {return "", false}
	defer delete(cwd)
	root, err := os.make_directory_temp(cwd, "socialauth-*", context.allocator)
	if !testing.expect(t, err == nil, "private fixture directory") {return "", false}
	if !testing.expect(t, os.change_mode(root, {.Read_User, .Write_User, .Execute_User}) == nil, "private fixture mode") {
		destroy_root(t, root)
		return "", false
	}
	return root, true
}

destroy_root :: proc(t: ^testing.T, root: string) {
	testing.expect(t, os.remove_all(root) == nil, "private fixture cleanup")
	delete(root)
}

expect_denied :: proc(t: ^testing.T, env: ^social.Env, need: social.Need, want: auth.Status, loc := #caller_location) {
	got, st := social.bind(env, need)
	defer social.binding_destroy(&got)
	testing.expect_value(t, st, want, loc = loc)
	testing.expect(t, social.binding_snapshot(&got) == auth.Policy_Binding{}, loc = loc)
}

@(test)
eight_bound_auth_journeys :: proc(t: ^testing.T) {
	root, ready := private_root(t)
	if !ready {return}
	defer destroy_root(t, root)
	store, opened := auth.open(root, false)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&store)
	peer: Peer
	env: social.Env
	setup_env(&env, &store, &peer)
	access, made := secret.make_secret("synthetic-access")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&access)
	fixtures := FIXTURES
	for row, at in fixtures {
		rights := [1]social.Right{row.right}
		targets := [1]string{"123"}
		roots := [1]string{"/private/fixture"}
		peer.policy = policy_for(row, rights[:], targets[:], roots[:])
		peer.grant = {subject = "synthetic-subject", client_id = "synthetic-client", scopes = row.scopes,
		              access = access, expires_at = 8000}
		n := need_for(row)
		expect_denied(t, &env, n, .Absent)
		wrong := n
		wrong.grant = fixtures[(at + 1) % len(fixtures)].right
		expect_denied(t, &env, wrong, .Invalid)
		testing.expect_value(t, peer.verify_calls, at)

		output: [1024]u8
		argv := [5]string{"login", "--account", row.account, "--role", social.role_text(row.profile)}
		code, end := social.run_auth(&env, row.family, argv[:], output[:], private_login, &peer)
		if !testing.expect(t, code == 0 && string(output[:end]) == "ok\n") {return}
		testing.expect_value(t, peer.verify_calls, at + 1)
		argv[0] = "status"
		code, end = social.run_auth(&env, row.family, argv[:], output[:])
		testing.expect(t, code == 0 && string(output[:end]) == "active\n")

		was_live := peer.live_calls
		binding, bound := social.bind(&env, n)
		defer social.binding_destroy(&binding)
		if !testing.expect_value(t, bound, auth.Status.Ok) {return}
		snapshot := social.binding_snapshot(&binding)
		testing.expect(t, snapshot.subject == row.subject && snapshot.generation == 1 && snapshot.login != {})
		testing.expect_value(t, social.binding_identity(&binding).subject, "synthetic-subject")
		testing.expect_value(t, peer.live_calls, was_live)
		got, leased := social.lease(&env, &binding)
		defer social.lease_destroy(&got)
		testing.expect(t, leased == .Ok && secret.expose(social.lease_secret(&got)) == "synthetic-access")
		testing.expect_value(t, social.revalidate(&env, &binding), auth.Status.Ok)
		if at == 0 {allocation_fences(t, &env, n, &binding)}
		wrong = n
		wrong.target = "other"
		expect_denied(t, &env, wrong, .Conflict)
		wrong = n
		wrong.file_root = "/private/fixture/other"
		expect_denied(t, &env, wrong, .Conflict)
		wrong = n
		wrong.limits.file_bytes += 1
		expect_denied(t, &env, wrong, .Conflict)
		legacy, refused := auth.inspect(&store, row.service, row.account)
		defer auth.summary_destroy(&legacy)
		testing.expect_value(t, refused, auth.Status.Conflict)
		argv[0] = "logout"
		code, end = social.run_auth(&env, row.family, argv[:], output[:])
		testing.expect(t, code == 0 && string(output[:end]) == "ok\n")
		testing.expect_value(t, social.revalidate(&env, &binding), auth.Status.Conflict)
		expect_denied(t, &env, n, .Revoked)
	}
}

@(test)
refresh_replacement_and_index_fences :: proc(t: ^testing.T) {
	root, ready := private_root(t)
	if !ready {return}
	defer destroy_root(t, root)
	store, opened := auth.open(root, false)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&store)
	env: social.Env
	peer: Peer
	setup_env(&env, &store, &peer)
	row := FIXTURES[1]
	rights := [1]social.Right{row.right}
	targets, roots := [1]string{"123"}, [1]string{"/private/fixture"}
	peer.policy = policy_for(row, rights[:], targets[:], roots[:])
	variation := peer.policy
	variation.scopes = "https://www.googleapis.com/auth/youtube.force-ssl"
	wrong_text, wrong_scope := social.policy_encode(variation, catalog)
	defer delete(wrong_text)
	testing.expect_value(t, wrong_scope, auth.Status.Invalid)
	peer.grant = {subject = "synthetic-subject", client_id = "synthetic-client", scopes = row.scopes,
	              expires_at = 1040}
	made: bool
	peer.grant.access, made = secret.make_secret("synthetic-access")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&peer.grant.access)
	peer.grant.refresh_key, made = secret.make_secret("synthetic-refresh")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&peer.grant.refresh_key)
	_, saved := social.login(&env, peer.policy, peer.grant, {})
	if !testing.expect_value(t, saved, auth.Status.Ok) {return}
	n := need_for(row)
	original, status := social.bind(&env, n)
	defer social.binding_destroy(&original)
	if !testing.expect_value(t, status, auth.Status.Ok) {return}
	before := social.binding_snapshot(&original)
	denied, lease_status := social.lease(&env, &original)
	defer social.lease_destroy(&denied)
	testing.expect(t, lease_status == .Conflict && social.lease_secret(&denied) == nil)
	testing.expect_value(t, peer.refresh_calls, 1)
	testing.expect_value(t, social.logout(&env, row.profile, row.account, before, revoke), auth.Status.Conflict)
	testing.expect_value(t, peer.revoke_calls, 0)
	fresh, fresh_status := social.bind(&env, n)
	defer social.binding_destroy(&fresh)
	if !testing.expect_value(t, fresh_status, auth.Status.Ok) {return}
	now := social.binding_snapshot(&fresh)
	testing.expect(t, now.generation == before.generation + 1 && now.login == before.login)

	peer.live = false
	testing.expect_value(t, social.revalidate(&env, &fresh), auth.Status.Cancelled)
	peer.live = true
	peer.active = false
	testing.expect_value(t, social.revalidate(&env, &fresh), auth.Status.Cancelled)
	peer.active = true
	testing.expect_value(t, social.revalidate(&env, &fresh), auth.Status.Ok)

	alias, aerr := strings.concatenate({root, "/google/yr.role-v1"})
	if !testing.expect(t, aerr == nil) {return}
	defer delete(alias)
	held, herr := strings.concatenate({root, "/google/held-role"})
	if !testing.expect(t, herr == nil) {return}
	defer delete(held)
	if !testing.expect(t, os.rename(alias, held) == nil, "remove role index from circulation") {return}
	testing.expect_value(t, social.revalidate(&env, &fresh), auth.Status.Conflict)
	expect_denied(t, &env, n, .Conflict)
	if !testing.expect(t, os.rename(held, alias) == nil, "recover fixture index") {return}

	replacement, made_replacement := secret.make_secret("synthetic-renewed")
	if !testing.expect(t, made_replacement) {return}
	defer secret.destroy(&replacement)
	new_grant := peer.grant
	new_grant.access, new_grant.expires_at = replacement, 6000
	_, replaced := social.login(&env, peer.policy, new_grant, {.Active, now.generation, now.login})
	if !testing.expect_value(t, replaced, auth.Status.Ok) {return}
	testing.expect_value(t, social.revalidate(&env, &fresh), auth.Status.Conflict)
	testing.expect_value(t, social.logout(&env, row.profile, row.account, now, revoke), auth.Status.Conflict)
	testing.expect_value(t, peer.revoke_calls, 0)
	replacement_bind, replacement_status := social.bind(&env, n)
	defer social.binding_destroy(&replacement_bind)
	if !testing.expect_value(t, replacement_status, auth.Status.Ok) {return}
	replacement_snapshot := social.binding_snapshot(&replacement_bind)
	testing.expect(t, replacement_snapshot.login != now.login && replacement_snapshot.generation == now.generation + 1)
	testing.expect_value(t, social.logout(&env, row.profile, row.account, replacement_snapshot, revoke), auth.Status.Ok)
	testing.expect_value(t, peer.revoke_calls, 1)
	auth.close(&store)
	store, opened = auth.open(root, false)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	expect_denied(t, &env, n, .Revoked)
}

Fault :: struct {
	backing: mem.Allocator,
	site, seen: int,
	hit: bool,
}

fault_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                    old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		site := f.seen
		f.seen += 1
		if site == f.site {
			f.hit = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
canonical_policy_and_cli_preflight :: proc(t: ^testing.T) {
	row := FIXTURES[0]
	rights := [1]social.Right{row.right}
	targets, roots := [2]string{"", "123"}, [2]string{"", "/private/fixture"}
	policy := policy_for(row, rights[:], targets[:], roots[:])
	encoded, st := social.policy_encode(policy, catalog)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	defer delete(encoded)
	decoded, decoded_st := social.policy_decode(encoded, policy.owner, catalog)
	defer social.policy_destroy(&decoded)
	testing.expect(t, decoded_st == .Ok && decoded.rights[0] == row.right &&
	                  decoded.targets[1] == "123" && decoded.roots[1] == "/private/fixture")
	output: [1024]u8
	status, end := social.run_auth(nil, .X, {"--help"}, output[:])
	testing.expect(t, status == 0 && strings.contains(string(output[:end]), "auth login --account ALIAS --role ROLE"))
	status, end = social.run_auth(nil, .X, {"login", "--role", "reader", "--token", "synthetic-access"}, output[:])
	testing.expect(t, status == 2 && end == 0)
	status, end = social.run_auth(nil, .YouTube, {"login", "--account", "yr", "--role", "admin"}, output[:])
	testing.expect(t, status == 2 && end == 0)
	for cut in 0 ..< len(encoded) {
		prefix, refused := social.policy_decode(encoded[:cut], policy.owner, catalog)
		defer social.policy_destroy(&prefix)
		testing.expect(t, refused != .Ok && prefix.version == 0)
	}
	for site in 0 ..= 3 {
		fault := Fault{backing = context.allocator, site = site}
		allocator := mem.Allocator{fault_alloc, &fault}
		result, decode_status := social.policy_decode(encoded, policy.owner, catalog, allocator)
		defer social.policy_destroy(&result, allocator)
		if fault.hit {
			testing.expect(t, decode_status == .Memory && result.version == 0)
		} else {
			testing.expect_value(t, decode_status, auth.Status.Ok)
		}
	}
	policy_ceiling(t, policy)
	targets[1] = "*"
	wildcard_text, wildcard := social.policy_encode(policy, catalog)
	defer delete(wildcard_text)
	testing.expect_value(t, wildcard, auth.Status.Invalid)
}


allocation_fences :: proc(t: ^testing.T, env: ^social.Env, n: social.Need, binding: ^social.Binding) {
	for stage in 0 ..< 2 {
		finished := false
		for site in 0 ..< 64 {
			fault := Fault{backing = context.allocator, site = site}
			allocator := mem.Allocator{fault_alloc, &fault}
			created: social.Binding
			leased: social.Lease
			st: auth.Status
			{
				context = context
				context.allocator = allocator
				if stage == 0 {created, st = social.bind(env, n, allocator)} else {leased, st = social.lease(env, binding)}
			}
			if fault.hit {
				testing.expect(t, st == .Memory && social.binding_snapshot(&created) == auth.Policy_Binding{} &&
				                  social.lease_secret(&leased) == nil, "allocation failure publishes no authority")
			} else {
				finished = testing.expect_value(t, st, auth.Status.Ok)
			}
			social.binding_destroy(&created)
			social.lease_destroy(&leased)
			if !fault.hit {break}
		}
		testing.expect(t, finished, "allocation controls reached the complete path")
	}
}


policy_ceiling :: proc(t: ^testing.T, baseline: social.Policy) {
	raw, err := make([]byte, social.POLICY_BYTES)
	if !testing.expect(t, err == nil) {return}
	defer delete(raw)
	raw[0] = '/'
	for &c in raw[1:] {c = 'p'}
	roots := [1]string{string(raw[:15000])}
	p := baseline
	p.roots = roots[:]
	sample, st := social.policy_encode(p, catalog)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	defer delete(sample)
	exact := 15000 + social.POLICY_BYTES - len(sample)
	if !testing.expect(t, exact >= 15000 && exact < len(raw)) {return}
	roots[0] = string(raw[:exact])
	limit, at_limit := social.policy_encode(p, catalog)
	defer delete(limit)
	testing.expect(t, at_limit == .Ok && len(limit) == social.POLICY_BYTES)
	decoded, decoded_status := social.policy_decode(limit, p.owner, catalog)
	defer social.policy_destroy(&decoded)
	testing.expect_value(t, decoded_status, auth.Status.Ok)
	roots[0] = string(raw[:exact + 1])
	overflow, beyond := social.policy_encode(p, catalog)
	defer delete(overflow)
	testing.expect(t, beyond == .Too_Large && overflow == "")
}
