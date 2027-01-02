#+test
package websettings

import "core:strings"
import "core:testing"

@(private = "file")
NOW :: i64(1000)

@(private = "file")
bytes :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

@(private = "file")
request_of :: proc(t: ^testing.T, body: string) -> Issue_Request {
	request, ok := parse_issue(bytes(body), NOW)
	testing.expect(t, ok, body)
	return request
}

@(private = "file")
digest :: proc(n: int) -> (d: [DIGEST_BYTES]u8) {
	d[0], d[1] = u8(n), u8(n >> 8)
	return
}

@(test)
issue_bodies_are_exact :: proc(t: ^testing.T) {
	request := request_of(t, `{"name":"ci \"one\" é","scope":"operate","expiresAt":1001}`)
	testing.expect_value(t, text_of(&request.name), `ci "one" é`)
	testing.expect_value(t, request.scope, Scope.Operate)
	testing.expect(t, request.has_expires && request.expires_at == 1001)
	open_ended := request_of(t, `{"scope":"admin","name":"a","expiresAt":null}`)
	testing.expect(t, !open_ended.has_expires)

	long := strings.repeat("n", NAME_MAX + 1, context.temp_allocator)
	for body in ([]string {
		"",
		"{}",
		`{"name":"a"}`,
		`{"scope":"read"}`,
		`{"name":"","scope":"read"}`,
		`{"name":" a","scope":"read"}`,
		`{"name":"a ","scope":"read"}`,
		`{"name":"a\nb","scope":"read"}`,
		`{"name":"a","scope":"root"}`,
		`{"name":"a","scope":"read","x":1}`,
		`{"name":"a","name":"a","scope":"read"}`,
		`{"name":"a","scope":"read","expiresAt":1000}`,
		`{"name":"a","scope":"read","expiresAt":0}`,
		`{"name":"a","scope":"read","expiresAt":-1}`,
		`{"name":"a","scope":"read","expiresAt":1.5}`,
		`{"name":"a","scope":"read","expiresAt":"1001"}`,
		`{"name":"a","scope":"read","expiresAt":99999999999999999999}`,
		`{"name":"a","scope":"read"}x`,
		`{"name":"a","scope":"read",}`,
		`{"name":"\ud800","scope":"read"}`,
		"{\"name\":\"\xff\",\"scope\":\"read\"}",
		strings.concatenate({`{"name":"`, long, `","scope":"read"}`}, context.temp_allocator),
	}) {
		_, ok := parse_issue(bytes(body), NOW)
		testing.expect(t, !ok, body)
	}
	exact := strings.concatenate({`{"name":"`, long[:NAME_MAX], `","scope":"read"}`}, context.temp_allocator)
	_ = request_of(t, exact)
}

@(test)
other_bodies_are_exact :: proc(t: ^testing.T) {
	require, ok := parse_policy(bytes(`{"requireClientKey":false}`))
	testing.expect(t, ok && !require)
	for body in ([]string{"{}", `{"requireClientKey":1}`, `{"requireClientKey":true,"requireClientKey":true}`, `[true]`}) {
		_, accepted := parse_policy(bytes(body))
		testing.expect(t, !accepted, body)
	}
	id, found := parse_revoke(bytes(`{"id":"ab-1_2"}`))
	testing.expect(t, found && text_of(&id) == "ab-1_2")
	for body in ([]string{"{}", `{"id":""}`, `{"id":"a/b"}`, `{"id":1}`, `{"id":"a"} {}`}) {
		_, accepted := parse_revoke(bytes(body))
		testing.expect(t, !accepted, body)
	}
	testing.expect(t, parse_empty(bytes(" { } ")))
	for body in ([]string{"", "[]", `{"a":1}`, "{}{}"}) {
		testing.expect(t, !parse_empty(bytes(body)), body)
	}
}

@(test)
revocation_is_terminal_and_repeatable :: proc(t: ^testing.T) {
	state := initial_state()
	testing.expect(t, state.require_client_key && state.revision == 0 && state.count == 0)
	request := request_of(t, `{"name":"a","scope":"read"}`)
	issued, record, code := decide_issue(state, request, NOW, "k1", digest(1))
	testing.expect_value(t, code, Code.Created)
	testing.expect(t, record.purpose == .Client && record.worker_id.len == 0 && record.activation == .Active)

	_, _, missing := decide_revoke(issued, "k2", NOW)
	testing.expect_value(t, missing, Code.Not_Found)
	revoked, first, ok := decide_revoke(issued, "k1", 2000)
	testing.expect(t, ok == .Ok && first.has_revoked && first.revoked_at == 2000 && revoked.revision == 2)
	again, second, repeat := decide_revoke(revoked, "k1", 3000)
	testing.expect(t, repeat == .Ok && second.revoked_at == 2000 && again.revision == 2)
	testing.expect_value(t, effective_activation(second), Activation.Revoked)
	stale := second
	stale.activation = .Active
	testing.expect_value(t, effective_activation(stale), Activation.Revoked)
}

@(test)
capacity_and_collisions_refuse_without_change :: proc(t: ^testing.T) {
	state := initial_state()
	request := request_of(t, `{"name":"a","scope":"read"}`)
	for i in 0 ..< MAX_KEYS {
		id := [3]u8{'k', u8('0' + i / 10), u8('0' + i % 10)}
		next, _, code := decide_issue(state, request, NOW, string(id[:]), digest(i + 1))
		testing.expect_value(t, code, Code.Created)
		state = next
		if i == 0 {
			_, _, same_id := decide_issue(state, request, NOW, string(id[:]), digest(500))
			_, _, same_digest := decide_issue(state, request, NOW, "other", digest(1))
			testing.expect(t, same_id == .Unavailable && same_digest == .Unavailable)
		}
	}
	after, _, full := decide_issue(state, request, NOW, "extra", digest(1000))
	testing.expect(t, full == .Capacity && after.count == MAX_KEYS && after.revision == state.revision)
}

@(test)
policy_moves_the_revision_only_on_change :: proc(t: ^testing.T) {
	state := initial_state()
	same, _ := decide_policy(state, true)
	testing.expect_value(t, same.revision, 0)
	changed, code := decide_policy(state, false)
	testing.expect(t, code == .Ok && changed.revision == 1 && !changed.require_client_key)
}

@(test)
documents_are_exact_and_fit :: proc(t: ^testing.T) {
	buf := make([]u8, DOCUMENT_MAX, context.temp_allocator)
	state := initial_state()
	testing.expect_value(t, render_list(buf, &state), `{"requireClientKey":true,"revision":0,"keys":[]}`)
	request := request_of(t, `{"name":"a\"b","scope":"admin","expiresAt":2000}`)
	next, record, _ := decide_issue(state, request, NOW, "k1", digest(1))
	item := `{"id":"k1","name":"a\"b","purpose":"client","workerID":null,"scope":"admin","createdAt":1000,"expiresAt":2000,"revokedAt":null,"activation":"active"}`
	listed := strings.concatenate({`{"requireClientKey":true,"revision":1,"keys":[`, item, `]}`}, context.temp_allocator)
	testing.expect_value(t, render_list(buf, &next), listed)
	issued := strings.concatenate({`{"key":`, item, `,"token":"t","revision":1}`}, context.temp_allocator)
	testing.expect_value(t, render_issued(buf, record, "t", 1), issued)
	testing.expect_value(t, render_policy(buf, false, 3), `{"requireClientKey":false,"revision":3}`)
	status, code := project_server_open(bytes("{}"), true, 4321)
	testing.expect_value(t, code, Code.Ok)
	testing.expect_value(t, render_server_open(buf, status), `{"enabled":true,"url":"http://127.0.0.1:4321"}`)
	_, disabled := project_server_open(bytes("{}"), false, 4321)
	_, invalid := project_server_open(bytes(`{"open":true}`), true, 4321)
	testing.expect(t, disabled == .Unavailable && invalid == .Invalid)

	// Every record at its widest still renders complete.
	wide := initial_state()
	quotes := strings.repeat(`\"`, NAME_MAX, context.temp_allocator)
	widest := request_of(t, strings.concatenate({`{"name":"`, quotes, `","scope":"operate","expiresAt":9223372036854775807}`}, context.temp_allocator))
	for i in 0 ..< MAX_KEYS {
		id := [ID_MAX]u8{}
		for &c in id {c = 'x'}
		id[0], id[1] = u8('0' + i / 10), u8('0' + i % 10)
		grown, _, ok := decide_issue(wide, widest, max(i64) - 1, string(id[:]), digest(i + 1))
		testing.expect_value(t, ok, Code.Created)
		revoked, _, _ := decide_revoke(grown, string(id[:]), max(i64))
		wide = revoked
	}
	document := render_list(buf, &wide)
	testing.expect(t, len(document) < DOCUMENT_MAX && strings.has_suffix(document, `"activation":"revoked"}]}`))
}

@(test)
tokens_stay_in_the_ordinary_namespace :: proc(t: ^testing.T) {
	payload := strings.repeat("A", TOKEN_PAYLOAD_LEN, context.temp_allocator)
	testing.expect(t, token_admitted(strings.concatenate({TOKEN_PREFIX, payload}, context.temp_allocator)))
	testing.expect(t, !token_admitted(strings.concatenate({PLUGIN_PREFIX, payload[4:]}, context.temp_allocator)))
	testing.expect(t, !token_admitted(strings.concatenate({TOKEN_PREFIX, payload[1:]}, context.temp_allocator)))
	testing.expect(t, !token_admitted(strings.concatenate({TOKEN_PREFIX, payload[1:], "+"}, context.temp_allocator)))
}
