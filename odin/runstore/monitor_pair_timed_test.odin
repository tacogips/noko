#+test
package runstore

// Versioned timed pair codec and its chain acceptance.

import rs "../runstate"
import "core:testing"

@(private = "file")
PAIR_TIME_MS :: 500

// The version field follows the magic.
@(private = "file")
VERSION_AT :: len(PAIR_MAGIC)

@(private = "file")
timed_digest :: proc(n: u8) -> Digest {
	d: Digest
	d[0] = n
	d[31] = 0x5a
	return d
}

@(private = "file")
timed_fixture :: proc(logged: bool) -> (c: Chain, p: Paired) {
	identity := rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
	key := rs.Key{identity = identity, ticket = {run_id = 7, serial = 1}, attempt = 1}
	c = Chain {
		manifest = {identity = identity, max_revision = 512, max_replacements = 1, root_limit = 6},
		commit = timed_digest(1), revision = 4, engine = 3, engine_head = 3,
		image = timed_digest(2), image_size = 100, attempt = 1,
	}
	p.primary = Evidence {
		revision = 5, digest = timed_digest(3), previous = c.commit, key = key,
		engine_before = 3, engine_after = 4, engine_head = 4, image_size = 120, image = timed_digest(4),
		request = timed_digest(5), sample_ms = 200, decision = PAIR_DECISION_COMPLETE,
		observed = true, observed_ms = PAIR_TIME_MS, logged = logged,
	}
	p.usage = Usage_Step {
		key = key, request = timed_digest(6), sample_ms = 200, engine_head = 4, engine_after = 5,
		image_size = 140, image = timed_digest(7),
	}
	return
}

// Seal edited bytes again so that only the edited field can refuse them.
@(private = "file")
reseal :: proc(bytes: []u8) {
	body := len(bytes) - len(Digest{})
	sum := pair_commit(bytes[:body])
	copy(bytes[body:], sum[:])
}

@(test)
timed_pair_round_trip_and_damage :: proc(t: ^testing.T) {
	testing.expect_value(t, PAIR_BYTES, 572)
	testing.expect_value(t, PAIR_TIMED_BYTES, 584)
	for logged in ([2]bool{false, true}) {
		_, p := timed_fixture(logged)
		bytes: [PAIR_TIMED_BYTES]u8
		n, commit := evidence_pair_bytes(p, &bytes)
		testing.expect_value(t, n, PAIR_TIMED_BYTES)
		got, got_commit, ok := evidence_pair_decode(bytes[:])
		testing.expect(t, ok && got == p && got_commit == commit)
		for i in 0 ..< PAIR_TIMED_BYTES {
			bad := bytes
			bad[i] ~= 1
			_, _, accepted := evidence_pair_decode(bad[:])
			testing.expect(t, !accepted)
		}
		_, _, short := evidence_pair_decode(bytes[:PAIR_TIMED_BYTES - 1])
		testing.expect(t, !short)
		long: [PAIR_TIMED_BYTES + 1]u8
		copy(long[:], bytes[:])
		_, _, trailing := evidence_pair_decode(long[:])
		testing.expect(t, !trailing)

		// Without an observation the version one bytes are unchanged.
		p.primary.observed, p.primary.observed_ms = false, 0
		old, old_commit := evidence_pair_encode(p)
		m, plain_commit := evidence_pair_bytes(p, &bytes)
		testing.expect_value(t, m, PAIR_BYTES)
		testing.expect(t, plain_commit == old_commit)
		testing.expect(t, string(bytes[:PAIR_BYTES]) == string(old[:]))
		plain, _, plain_ok := evidence_pair_decode(bytes[:PAIR_BYTES])
		testing.expect(t, plain_ok && plain == p)
	}
}

@(test)
timed_pair_refuses_version_and_length_mismatch :: proc(t: ^testing.T) {
	_, p := timed_fixture(false)
	timed: [PAIR_TIMED_BYTES]u8
	n, _ := evidence_pair_bytes(p, &timed)
	testing.expect_value(t, n, PAIR_TIMED_BYTES)
	reseal(timed[:])
	_, _, control := evidence_pair_decode(timed[:])
	testing.expect(t, control)
	timed[VERSION_AT] = PAIR_VERSION
	reseal(timed[:])
	_, _, old_version := evidence_pair_decode(timed[:])
	testing.expect(t, !old_version)

	p.primary.observed, p.primary.observed_ms = false, 0
	plain, _ := evidence_pair_encode(p)
	plain[VERSION_AT] = PAIR_TIMED_VERSION
	reseal(plain[:])
	_, _, new_version := evidence_pair_decode(plain[:])
	testing.expect(t, !new_version)
}

@(test)
timed_pair_time_bound_and_chain :: proc(t: ^testing.T) {
	c, p := timed_fixture(false)
	bytes: [PAIR_TIMED_BYTES]u8
	over := p
	over.primary.observed_ms = EVIDENCE_TIME_MAX + 1
	n, empty := evidence_pair_bytes(over, &bytes)
	testing.expect_value(t, n, 0)
	testing.expect(t, empty == Digest{})

	over.primary.observed_ms = EVIDENCE_TIME_MAX
	n, _ = evidence_pair_bytes(over, &bytes)
	testing.expect_value(t, n, PAIR_TIMED_BYTES)

	size, commit := evidence_pair_bytes(p, &bytes)
	decoded, decoded_commit, ok := evidence_pair_decode(bytes[:size])
	testing.expect(t, ok && decoded_commit == commit)
	testing.expect_value(t, chain_accept_pair(&c, decoded, decoded_commit, p.primary.digest), Chain_Reason.None)
	testing.expect(t, c.observed && c.observed_ms == PAIR_TIME_MS && c.engine == 5 && c.commit == commit)
}
