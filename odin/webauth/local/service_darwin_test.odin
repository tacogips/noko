#+test
package weblocal

// Native tests over synthetic records below WEB_AUTH_TEST_ROOT with a synthetic
// authenticator. No token or key appears in a failure message.

import wa ".."
import au "../../authusers"
import authlocal "../../authusers/local"
import auth "../../../tests/web_auth_accounts/authenticator"
import "core:os"
import "core:strings"
import "core:testing"

TEST_ROOT :: #config(WEB_AUTH_TEST_ROOT, "")

@(private = "file")
ORIGIN :: "http://localhost:8787"

@(private = "file")
NOW :: i64(1_800_000_000) * wa.NS_PER_SECOND

@(private = "file")
encoded :: proc(data: []u8) -> string {
	buffer := make([]u8, wa.base64url_length(len(data)), context.temp_allocator)
	text, _ := wa.base64url_encode(buffer, data)
	return text
}

@(private = "file")
enroll :: proc(t: ^testing.T, service: ^Service, token: string, key: auth.Key) -> Session_Issue {
	options, err := register_options(service, token, NOW, context.temp_allocator)
	testing.expect_value(t, err, wa.Error.None)
	challenge := options.challenge
	made := auth.register(key, ORIGIN, challenge[:], 1, allocator = context.temp_allocator)
	input := wa.Registration_Input {
		type               = "public-key",
		id                 = encoded(made.raw_id),
		raw_id             = made.raw_id,
		client_data_json   = made.client_data,
		attestation_object = made.attestation,
	}
	id := options.ceremony_id
	issue, finished := register_finish(service, string(id[:]), input, context.temp_allocator, NOW + 1, context.temp_allocator)
	testing.expect_value(t, finished, wa.Error.None)
	_, again := register_finish(service, string(id[:]), input, context.temp_allocator, NOW + 1, context.temp_allocator)
	testing.expect_value(t, again, wa.Error.Expired)
	return issue
}

@(private = "file")
sign_in :: proc(service: ^Service, key: auth.Key, user: au.Id, counter: u32, at: i64, delay: i64 = 1) -> (Session_Issue, wa.Error) {
	options, err := login_options(service, false, at)
	if err != .None {return {}, err}
	challenge := options.challenge
	made := auth.assert_login(key, ORIGIN, challenge[:], counter, allocator = context.temp_allocator)
	handle := user
	input := wa.Assertion_Input {
		type               = "public-key",
		id                 = encoded(made.raw_id),
		raw_id             = made.raw_id,
		client_data_json   = made.client_data,
		authenticator_data = made.authenticator_data,
		signature          = made.signature,
		user_handle        = handle[:],
	}
	id := options.ceremony_id
	return login_finish(service, string(id[:]), input, context.temp_allocator, at + delay, context.temp_allocator)
}

@(test)
lifecycle_persists_expires_and_honors_revocation :: proc(t: ^testing.T) {
	testing.expect(t, TEST_ROOT != "", "WEB_AUTH_TEST_ROOT is required")
	root := strings.concatenate({TEST_ROOT, "/lifecycle"}, context.temp_allocator)
	users, open_err := authlocal.open(root, ORIGIN, context.temp_allocator)
	testing.expect_value(t, open_err, authlocal.Error.None)
	invitation, invite_err := authlocal.invite(&users, "ada", {now = NOW})
	testing.expect_value(t, invite_err, authlocal.Error.None)
	defer authlocal.release_issued(&invitation)

	service, err := open(root, ORIGIN)
	testing.expect_value(t, err, wa.Error.None)
	if err != .None {return}
	defer close(service)
	key := auth.Key{.Es256, 3}
	issued := enroll(t, service, string(invitation.token), key)
	testing.expect_value(t, issued.name, "ada")
	token := issued.token
	_, reused := register_options(service, string(invitation.token), NOW, context.temp_allocator)
	testing.expect_value(t, reused, wa.Error.Not_Found)

	name, status_err := status(service, string(token[:]), NOW + 2, context.temp_allocator)
	testing.expect(t, status_err == .None && name == "ada")
	expired, _ := status(service, string(token[:]), NOW + 1 + wa.SESSION_TTL_SECONDS * wa.NS_PER_SECOND, context.temp_allocator)
	testing.expect_value(t, expired, "")

	user := invitation.user
	_, late := sign_in(service, key, user, 2, NOW + 3, wa.CEREMONY_TTL_SECONDS * wa.NS_PER_SECOND)
	testing.expect_value(t, late, wa.Error.Expired)
	_, stale := sign_in(service, key, user, 1, NOW + 4)
	testing.expect_value(t, stale, wa.Error.Unauthorized)
	second, login_err := sign_in(service, key, user, 2, NOW + 5)
	testing.expect_value(t, login_err, wa.Error.None)
	live := second.token
	testing.expect_value(t, logout(service, string(live[:])), wa.Error.None)
	after_logout, _ := status(service, string(live[:]), NOW + 6, context.temp_allocator)
	testing.expect_value(t, after_logout, "")

	third, third_err := sign_in(service, key, user, 3, NOW + 7)
	testing.expect_value(t, third_err, wa.Error.None)
	held := third.token
	credential := encoded(auth.credential_id(key, context.temp_allocator))
	testing.expect_value(t, authlocal.revoke_key(&users, "unknown"), authlocal.Error.Missing)
	testing.expect_value(t, authlocal.revoke_key(&users, credential, {fault = .Rename}), authlocal.Error.Unavailable)
	still, _ := status(service, string(held[:]), NOW + 8, context.temp_allocator)
	testing.expect_value(t, still, "ada")
	testing.expect_value(t, authlocal.revoke_key(&users, credential), authlocal.Error.None)
	testing.expect_value(t, authlocal.revoke_key(&users, credential), authlocal.Error.None)
	revoked, _ := status(service, string(held[:]), NOW + 9, context.temp_allocator)
	testing.expect_value(t, revoked, "")
	credentials := strings.concatenate({root, "/credentials.json"}, context.temp_allocator)
	before, read_err := os.read_entire_file(credentials, context.temp_allocator)
	if read_err != nil {testing.fail(t); return}
	tally, counted := sql_count(service.db, "SELECT count(*) FROM web_auth_sessions")
	testing.expect(t, counted)
	reopened, reopened_err := open(root, ORIGIN)
	testing.expect_value(t, reopened_err, wa.Error.None)
	if reopened_err != .None {return}
	defer close(reopened)
	readers := [?]^Service{service, reopened}
	rejected_keys := [?]auth.Key{{.Es256, 4}, key}
	for reader in readers {
		for rejected_key in rejected_keys {
			refused, denied := sign_in(reader, rejected_key, user, 4, NOW + 10)
			empty: Session_Issue
			// Do not print tokens even if the assertion fails.
			testing.expect(t, denied == .Unauthorized && refused == empty)
			after_count, count_ok := sql_count(reader.db, "SELECT count(*) FROM web_auth_sessions")
			testing.expect(t, count_ok && after_count == tally)
			after, after_err := os.read_entire_file(credentials, context.temp_allocator)
			// The unchanged record includes the persisted signature counter.
			testing.expect(t, after_err == nil && string(after) == string(before))
		}
	}
}
