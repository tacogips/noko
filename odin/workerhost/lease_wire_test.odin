#+test
package workerhost

import "core:crypto"
import "core:testing"
import placement "../placement"

@(test)
lease_wire_authenticates_every_payload_and_session :: proc(t: ^testing.T) {
	key := placement.Digest{0 = 9}
	transcript := Lease_Transcript{
		realm = {0 = 1}, controller_nonce = {0 = 2}, peer_nonce = {0 = 3},
		evidence = {peer = {0 = 'a'}, instance = {0 = 4}, epoch = 1,
			policy = 5, policy_digest = {0 = 6}, image = {0 = 7}, capacity = 1, native = true},
	}
	encoded := lease_encode_transcript(&transcript)
	parsed, valid := lease_decode_transcript(encoded[:])
	testing.expect(t, valid && parsed == transcript)
	expected := lease_proof(&key, .To_Peer, &transcript)
	reflected := lease_proof(&key, .To_Controller, &transcript)
	testing.expect(t, crypto.compare_constant_time(expected[:], reflected[:]) == 0)
	wrong := transcript
	wrong.evidence.epoch += 1
	old := lease_session(&key, &wrong, false)
	sender := lease_session(&key, &transcript, true)
	receiver := lease_session(&key, &transcript, false)
	frame: [256]u8
	body := []u8{1, 2, 3}
	n := lease_seal(&sender, .Assign, body, frame[:])
	testing.expect(t, n > 0)
	if n == 0 {return}
	_, _, old_ok := lease_unseal(&old, frame[:n])
	testing.expect(t, !old_ok)
	_, _, reflected_ok := lease_unseal(&sender, frame[:n])
	testing.expect(t, !reflected_ok)
	frame[32] += 1
	_, _, corrupt := lease_unseal(&receiver, frame[:n])
	testing.expect(t, !corrupt && receiver.received == 0, "modified payload was accepted without its tag")
	frame[32] -= 1
	_, _, partial := lease_unseal(&receiver, frame[:n - 1])
	testing.expect(t, !partial)
	_, _, trailing := lease_unseal(&receiver, frame[:n + 1])
	testing.expect(t, !trailing)
	kind, payload, accepted := lease_unseal(&receiver, frame[:n])
	testing.expect(t, accepted && kind == .Assign && string(payload) == string(body))
	_, _, repeated := lease_unseal(&receiver, frame[:n])
	testing.expect(t, !repeated && receiver.received == 1)
	testing.expect_value(t, lease_seal(&sender, .Result, nil, frame[:]), 0)
	testing.expect_value(t, lease_seal(&sender, .Go, nil, frame[:1]), 0)
	testing.expect_value(t, sender.sent, u64(1))
}

@(test)
lease_parser_uses_exact_options_and_ids :: proc(t: ^testing.T) {
	testing.expect(t, !lease_selected({"--root", "--peer", "--allow-native"}))
	testing.expect(t, !lease_selected({"--peer=a"}))
	testing.expect(t, lease_selected({"--root", "/private/fixture", "--peer", "a"}))
	args, ok := lease_parse_args("classify", {"--root", "/private/fixture", "--remote-only", "a2-b", "--isolation", "container"})
	testing.expect(t, ok && args.role == .Operate && !args.native && args.isolation == "container")
	_, ok = lease_parse_args("inspect", {"--root", "/private/fixture", "--peer", "A"})
	testing.expect(t, !ok)
	_, ok = lease_parse_args("resume", {"--root", "/private/fixture", "--controller", "--peer", "b"})
	testing.expect(t, !ok)
	_, ok = lease_parse_args("cancel", {"--root", "/private/fixture", "--remote-only", "a\x00"})
	testing.expect(t, !ok)
	_, ok = lease_parse_args("inspect", {"--root", "/private/fixture", "--peer", "a", "--allow-native"})
	testing.expect(t, !ok)
}

@(test)
lease_tuple_pins_isolation_limits_and_digest :: proc(t: ^testing.T) {
	tuple := placement.Lease_Tuple{
		binding = {epoch = 1, attempt = 1, gen = 1, deadline = 5000},
		realm = {0 = 1}, peer = {0 = 'a'}, instance = {0 = 3}, policy = 5,
		policy_digest = {0 = 4}, image = {0 = 5}, attempt_cap = 2, charge_cap = 1,
		input = {{0 = 6}, 2, 7, {0 = 8}, {0 = 9}},
	}
	bytes := placement.lease_encode_tuple(&tuple)
	got, ok := placement.lease_decode_tuple(bytes[:])
	testing.expect(t, ok && got == tuple)
	bytes[6] -= 1 // nofile
	_, ok = placement.lease_decode_tuple(bytes[:])
	testing.expect(t, !ok)
}
