#+test
package runstore

// Paired evidence codec and chain rules (RC3).

import rs "../runstate"
import "core:testing"

@(private = "file")
pair_digest :: proc(n: u8) -> Digest {
	d: Digest
	d[0] = n
	d[31] = 0x5a
	return d
}

@(private = "file")
pair_fixture :: proc() -> (c: Chain, p: Paired) {
	identity := rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
	key := rs.Key{identity = identity, ticket = {run_id = 7, serial = 1}, attempt = 1}
	c = Chain {
		manifest = {identity = identity, max_revision = 512, max_replacements = 1, root_limit = 6},
		commit = pair_digest(1), revision = 4, engine = 3, engine_head = 3,
		image = pair_digest(2), image_size = 100, attempt = 1,
	}
	p.primary = Evidence {
		revision = 5, digest = pair_digest(3), previous = c.commit, key = key,
		engine_before = 3, engine_after = 4, engine_head = 4, image_size = 120, image = pair_digest(4),
		request = pair_digest(5), sample_ms = 200, decision = PAIR_DECISION_COMPLETE,
	}
	p.usage = Usage_Step {
		key = key, request = pair_digest(6), sample_ms = 200, engine_head = 4, engine_after = 5,
		image_size = 140, image = pair_digest(7),
	}
	return
}

@(test)
pair_round_trip_and_damage :: proc(t: ^testing.T) {
	_, p := pair_fixture()
	bytes, commit := evidence_pair_encode(p)
	got, got_commit, ok := evidence_pair_decode(bytes[:])
	testing.expect(t, ok && got == p && got_commit == commit)
	for i in 0 ..< PAIR_BYTES {
		bad := bytes
		bad[i] ~= 1
		_, _, accepted := evidence_pair_decode(bad[:])
		testing.expect(t, !accepted)
	}
	_, _, short := evidence_pair_decode(bytes[:PAIR_BYTES - 1])
	testing.expect(t, !short)
	long: [PAIR_BYTES + 1]u8
	copy(long[:], bytes[:])
	_, _, trailing := evidence_pair_decode(long[:])
	testing.expect(t, !trailing)
	// The single entry codec keeps rejecting the paired bytes.
	_, _, single := evidence_decode(bytes[:])
	testing.expect(t, !single)
}

@(test)
pair_shapes_are_closed :: proc(t: ^testing.T) {
	_, good := pair_fixture()
	bad: [6]Paired
	for &p in bad {
		p = good
	}
	bad[0].usage.engine_after += 1
	bad[1].usage.engine_head += 1
	bad[2].usage.key.attempt = 2
	bad[3].usage.sample_ms += 1
	bad[4].primary.decision = 3
	bad[5].usage.image = bad[5].primary.image
	for p in bad {
		bytes, _ := evidence_pair_encode(p)
		_, _, ok := evidence_pair_decode(bytes[:])
		testing.expect(t, !ok)
	}
}

@(test)
pair_advances_two_steps_only_as_a_pair :: proc(t: ^testing.T) {
	c, p := pair_fixture()
	_, commit := evidence_pair_encode(p)
	before := c
	testing.expect_value(t, chain_accept_pair(&c, p, commit, pair_digest(9)), Chain_Reason.Replaced)
	testing.expect(t, c == before)
	// A generic entry can never jump two engine revisions.
	jump := p.primary
	jump.engine_after = 5
	testing.expect_value(t, chain_check(before, jump, jump.digest), Chain_Reason.Engine)
	testing.expect_value(t, chain_accept_pair(&c, p, commit, p.primary.digest), Chain_Reason.None)
	testing.expect(t, c.engine == 5 && c.image == p.usage.image && c.image_size == 140)
	testing.expect(t, c.commit == commit && c.revision == 5 && c.charged == 0 && c.replaced == 0)
}

@(test)
pair_replacement_binds_the_old_key :: proc(t: ^testing.T) {
	c, p := pair_fixture()
	old := p.usage.key
	fresh := old
	fresh.attempt = 2
	p.primary.key = fresh
	p.primary.decision = DECISION_REPLACE
	p.primary.charge = 1
	record := rs.Record{identity = old.identity, expected = 4, revision = 5, event = {op = .Replace_Reserve, key = old}, issued_count = 1}
	record.issued[0] = fresh
	_, commit := evidence_pair_encode(p)
	wrong := record
	wrong.event.key.attempt = 7
	testing.expect_value(t, chain_accept_pair_replace(&c, p, commit, p.primary.digest, wrong, 8), Chain_Reason.Key)
	testing.expect_value(t, chain_accept_pair(&c, p, commit, p.primary.digest), Chain_Reason.Malformed)
	testing.expect_value(t, chain_accept_pair_replace(&c, p, commit, p.primary.digest, record, 8), Chain_Reason.None)
	testing.expect(t, c.engine == 5 && c.charged == 1 && c.replaced == 1 && c.attempt == 2)
}
