package socialauth_consumer

import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import auth "../../odin/connectors/auth"
import google "../../odin/connectors/google"
import secret "../../odin/connectors/secret"
import social "../../odin/connectors/socialauth"

Reader_Scope :: "https://www.googleapis.com/auth/youtube.readonly"
Token_URL :: "https://oauth2.googleapis.com/token"
Inspect_URL :: "https://oauth2.googleapis.com/tokeninfo"

Refresh_Reply :: enum {Rotate, Lost, Not_Sent, Incomplete}

Google_Peer :: struct {
	socket: net.TCP_Socket,
	connected, bad_state, wrong_subject, rotated, bad: bool,
	refresh_reply: Refresh_Reply,
	signins, refreshes, inspections: int,
}

form_value :: proc(data, name: string) -> string {
	rest := data
	for rest != "" {
		part, _, tail := strings.partition(rest, "&")
		key, _, value := strings.partition(part, "=")
		if key == name {
			result, ok := net.percent_decode(value, context.temp_allocator)
			return result if ok else ""
		}
		rest = tail
	}
	return ""
}

// Simulate a browser solely over the listener's random loopback port.
browser_reply :: proc(ctx: rawptr, line: string) {
	if !strings.has_prefix(line, "https://accounts.google.com/o/oauth2/v2/auth?") {return}
	p := (^Google_Peer)(ctx)
	query := line[len("https://accounts.google.com/o/oauth2/v2/auth?"):]
	state := form_value(query, "state")
	redirect := form_value(query, "redirect_uri")
	prefix := "http://127.0.0.1:"
	if !strings.has_prefix(redirect, prefix) || len(state) != 43 ||
	   form_value(query, "scope") != Reader_Scope ||
	   form_value(query, "client_id") != "synthetic-client" ||
	   form_value(query, "code_challenge_method") != "S256" ||
	   len(form_value(query, "code_challenge")) != 43 {
		p.bad = true
		return
	}
	port, _, path := strings.partition(redirect[len(prefix):], "/")
	n, parsed := strconv.parse_int(port, 10)
	if !parsed || n <= 0 || n > 65535 || path != "cb" {p.bad = true; return}
	socket, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = int(n)})
	if dial_err != nil {p.bad = true; return}
	p.socket, p.connected = socket, true
	response_state := "wrong-state" if p.bad_state else state
	request := fmt.tprintf("GET /cb?state=%s&code=synthetic-code HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", response_state)
	bytes := transmute([]u8)request
	for len(bytes) > 0 {
		written, err := net.send_tcp(socket, bytes)
		if err != nil || written <= 0 || written > len(bytes) {p.bad = true; return}
		bytes = bytes[written:]
	}
}

reply :: proc(body: string) -> google.Post_Result {
	return {status = 200, body = transmute([]u8)body}
}

post :: proc(env: ^google.Env, url: string, form: []u8) -> google.Post_Result {
	p := (^Google_Peer)(env.ctx)
	text := string(form)
	switch url {
	case Token_URL:
		if form_value(text, "client_id") != "synthetic-client" {p.bad = true; return {status = 400}}
		switch form_value(text, "grant_type") {
		case "authorization_code":
			p.signins += 1
			if form_value(text, "code") != "synthetic-code" || len(form_value(text, "code_verifier")) != 43 {
				p.bad = true
				return {status = 400}
			}
			p.rotated = false
			return reply(`{"access_token":"synthetic-google","refresh_token":"synthetic-refresh","expires_in":120,"scope":"` + Reader_Scope + `"}`)
		case "refresh_token":
			p.refreshes += 1
			expected := "synthetic-next" if p.rotated else "synthetic-refresh"
			if form_value(text, "refresh_token") != expected {p.bad = true; return {status = 400}}
			switch p.refresh_reply {
			case .Lost: return {failed = .Io, sent_unknown = true}
			case .Not_Sent: return {failed = .Connect}
			case .Incomplete: return {failed = .Io, status = 200}
			case .Rotate: p.rotated = true
			}
			return reply(`{"access_token":"synthetic-new","refresh_token":"synthetic-next","expires_in":120}`)
		}
	case Inspect_URL:
		p.inspections += 1
		token := form_value(text, "access_token")
		if token != "synthetic-google" && token != "synthetic-new" {p.bad = true; return {status = 400}}
		if p.wrong_subject {
			return reply(`{"sub":"foreign-subject","aud":"synthetic-client","scope":"` + Reader_Scope + `","exp":"9900"}`)
		}
		return reply(`{"sub":"synthetic-subject","aud":"synthetic-client","scope":"` + Reader_Scope + `","exp":"9900"}`)
	}
	p.bad = true
	return {status = 400}
}

close_browser :: proc(p: ^Google_Peer) {
	if p.connected {net.close(p.socket)}
	p.connected = false
}

@(test)
google_loopback_and_private_token_inspection :: proc(t: ^testing.T) {
	root, ready := private_root(t)
	if !ready {return}
	defer destroy_root(t, root)
	store, opened := auth.open(root, false)
	if !testing.expect_value(t, opened, auth.Status.Ok) {return}
	defer auth.close(&store)
	peer: Peer
	env: social.Env
	setup_env(&env, &store, &peer)
	google_peer: Google_Peer
	defer close_browser(&google_peer)
	g := google.Env{
		store = &store, ctx = &google_peer, say = browser_reply, post = post,
		now = proc(_: rawptr) -> i64 {return 1000},
	}
	adapter := google.Social_Provider{&g, &env.gate}
	env.provider = google.social_provider(&adapter)
	row := FIXTURES[1]
	rights := [1]social.Right{row.right}
	targets, roots := [1]string{"123"}, [1]string{"/private/fixture"}
	policy := policy_for(row, rights[:], targets[:], roots[:])
	config := google.Client_Config{client_id = "synthetic-client", path = "/cb"}

	google_peer.bad_state = true
	wrong := google.social_sign_in(&g, &env, policy, &config, 1 * time.Second)
	close_browser(&google_peer)
	testing.expect_value(t, wrong, google.Status.Timed_Out)
	testing.expect(t, !google_peer.bad && google_peer.signins == 0 && google_peer.inspections == 0)
	expect_denied(t, &env, need_for(row), .Absent)

	google_peer.bad_state, google_peer.wrong_subject = false, true
	mismatch := google.social_sign_in(&g, &env, policy, &config, 2 * time.Second)
	close_browser(&google_peer)
	testing.expect_value(t, mismatch, google.Status.Replaced)
	expect_denied(t, &env, need_for(row), .Absent)
	testing.expect(t, !google_peer.bad && google_peer.signins == 1 && google_peer.inspections == 1)

	google_peer.wrong_subject = false
	signed_in := google.social_sign_in(&g, &env, policy, &config, 2 * time.Second)
	close_browser(&google_peer)
	if !testing.expect_value(t, signed_in, google.Status.Ok) {return}
	bound, checked := social.bind(&env, need_for(row))
	defer social.binding_destroy(&bound)
	if !testing.expect_value(t, checked, auth.Status.Ok) {return}
	lease, got := social.lease(&env, &bound)
	defer social.lease_destroy(&lease)
	testing.expect(t, got == .Ok && secret.expose(social.lease_secret(&lease)) == "synthetic-google")

	expected := social.binding_snapshot(&bound)
	testing.expect_value(t, social.refresh(&env, row.profile, row.account, expected), auth.Status.Ok)
	testing.expect_value(t, social.revalidate(&env, &bound), auth.Status.Conflict)
	current, seen := social.observe(&env, row.profile, row.account)
	defer auth.summary_destroy(&current)
	if !testing.expect_value(t, seen, auth.Status.Ok) {return}
	renewed, renewed_st := social.bind(&env, need_for(row))
	defer social.binding_destroy(&renewed)
	if !testing.expect_value(t, renewed_st, auth.Status.Ok) {return}
	next := social.binding_snapshot(&renewed)
	testing.expect(t, auth.matches_policy_binding(next, current) &&
	                  next.login == expected.login && next.generation == expected.generation + 1)
	renewed_lease, leased := social.lease(&env, &renewed)
	testing.expect(t, leased == .Ok && secret.expose(social.lease_secret(&renewed_lease)) == "synthetic-new")
	social.lease_destroy(&renewed_lease)

	google_peer.refresh_reply = .Lost
	testing.expect_value(t, social.refresh(&env, row.profile, row.account, next), auth.Status.Login_Required)
	expect_denied(t, &env, need_for(row), .Login_Required)
	expect_google_refresh_fenced(t, &env, row, &renewed)
	testing.expect(t, !google_peer.bad && google_peer.signins == 2 &&
	                  google_peer.refreshes == 2 && google_peer.inspections == 3)

	// Sign in again through the same public path to distinguish a
	// definite pre-send failure from a lost body after HTTP 200.
	signed_in = google.social_sign_in(&g, &env, policy, &config, 2 * time.Second)
	close_browser(&google_peer)
	if !testing.expect_value(t, signed_in, google.Status.Ok) {return}
	restored, restored_st := social.bind(&env, need_for(row))
	defer social.binding_destroy(&restored)
	if !testing.expect_value(t, restored_st, auth.Status.Ok) {return}
	restored_snapshot := social.binding_snapshot(&restored)
	google_peer.refresh_reply = .Not_Sent
	testing.expect_value(t, social.refresh(&env, row.profile, row.account, restored_snapshot), auth.Status.Refresh_Failed)
	testing.expect_value(t, social.revalidate(&env, &restored), auth.Status.Ok)
	testing.expect(t, !google_peer.bad && google_peer.signins == 3 &&
	                  google_peer.refreshes == 3 && google_peer.inspections == 4)

	google_peer.refresh_reply = .Incomplete
	testing.expect_value(t, social.refresh(&env, row.profile, row.account, restored_snapshot), auth.Status.Login_Required)
	expect_denied(t, &env, need_for(row), .Login_Required)
	expect_google_refresh_fenced(t, &env, row, &restored)
	testing.expect(t, !google_peer.bad && google_peer.signins == 3 &&
	                  google_peer.refreshes == 4 && google_peer.inspections == 4)
}

expect_google_refresh_fenced :: proc(t: ^testing.T, env: ^social.Env, row: Fixture, binding: ^social.Binding) {
	old := social.binding_snapshot(binding)
	rejected, st := social.observe(env, row.profile, row.account)
	defer auth.summary_destroy(&rejected)
	testing.expect_value(t, st, auth.Status.Ok)
	testing.expect(t, rejected.state == .Rejected && rejected.login == old.login &&
	                  rejected.generation == old.generation + 1 &&
	                  rejected.subject == old.subject && rejected.policy == old.policy)
	stale, leased := social.lease(env, binding)
	defer social.lease_destroy(&stale)
	testing.expect_value(t, leased, auth.Status.Conflict)
	testing.expect(t, social.lease_secret(&stale) == nil)
	testing.expect_value(t, social.refresh(env, row.profile, row.account, old), auth.Status.Conflict)
}
