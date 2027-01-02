package ceremony

// Production verification of synthetic authenticator output. It lives outside
// odin/webauth because the software authenticator imports that package.

import au "../../../odin/authusers"
import wa "../../../odin/webauth"
import auth "../authenticator"
import "core:testing"

@(private = "file")
ORIGIN :: "http://localhost:8787"

@(private = "file")
registration_of :: proc(made: auth.Registration, id: []u8, challenge: [32]u8) -> wa.Registration_Input {
	text, _ := wa.base64url_encode(id, made.raw_id)
	return {
		type = "public-key",
		id = text,
		raw_id = made.raw_id,
		client_data_json = made.client_data,
		attestation_object = made.attestation,
		origin = ORIGIN,
		challenge = challenge,
	}
}

@(test)
synthetic_registration_and_assertion_verify_for_both_algorithms :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	challenge: [32]u8
	challenge[0] = 9
	user := au.Id{0 = 1}
	for alg in ([]au.Key_Algorithm{.Es256, .Ed25519}) {
		key := auth.Key{alg, 7}
		id: [64]u8
		made := auth.register(key, ORIGIN, challenge[:], 1)
		input := registration_of(made, id[:], challenge)
		stored, err := wa.verify_registration(input, context.temp_allocator)
		testing.expect_value(t, err, wa.Error.None)
		testing.expect(t, au.valid_credential_key(stored) && au.valid_credential_id(stored.id))
		stored.user = user

		login := auth.assert_login(key, ORIGIN, challenge[:], 2)
		subject := user
		asserted := wa.Assertion_Input {
			type = "public-key",
			id = input.id,
			raw_id = login.raw_id,
			client_data_json = login.client_data,
			authenticator_data = login.authenticator_data,
			signature = login.signature,
			user_handle = subject[:],
			origin = ORIGIN,
			challenge = challenge,
		}
		count, _, verified := wa.verify_assertion(asserted, stored, context.temp_allocator)
		testing.expect_value(t, verified, wa.Error.None)
		testing.expect_value(t, count, u32(2))

		replayed := stored
		replayed.sign_count = 2
		_, _, stale := wa.verify_assertion(asserted, replayed, context.temp_allocator)
		testing.expect_value(t, stale, wa.Error.Unauthorized)
		other := asserted
		other.challenge[0] = 10
		_, _, wrong_challenge := wa.verify_assertion(other, stored, context.temp_allocator)
		testing.expect_value(t, wrong_challenge, wa.Error.Unauthorized)
		another := auth.assert_login({alg, 8}, ORIGIN, challenge[:], 2)
		forged := asserted
		forged.signature = another.signature
		_, _, wrong_key := wa.verify_assertion(forged, stored, context.temp_allocator)
		testing.expect_value(t, wrong_key, wa.Error.Unauthorized)

		packed := auth.register(key, ORIGIN, challenge[:], 1, format = "packed")
		_, unsupported := wa.verify_registration(registration_of(packed, id[:], challenge), context.temp_allocator)
		testing.expect_value(t, unsupported, wa.Error.Unauthorized)
		unverified := auth.register(key, ORIGIN, challenge[:], 1, flags = wa.FLAG_USER_PRESENT)
		_, absent := wa.verify_registration(registration_of(unverified, id[:], challenge), context.temp_allocator)
		testing.expect_value(t, absent, wa.Error.Unauthorized)
	}
}
