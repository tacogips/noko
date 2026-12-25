#+test
package runstore

import "core:testing"

// The version one bytes of an entry without an observation are unchanged and
// the timed suffix is bound inside the entry commitment.
@(test)
evidence_time_suffix_is_versioned_and_committed :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	plain := mon_entry(h, c, 2)
	legacy, legacy_commit := evidence_encode(plain)
	out: [EVIDENCE_TIMED_BYTES]u8
	n, commit := evidence_bytes(plain, &out)
	testing.expect_value(t, n, EVIDENCE_BYTES)
	testing.expect(t, commit == legacy_commit)
	testing.expect(t, string(out[:n]) == string(legacy[:]))
	testing.expect_value(t, EVIDENCE_BYTES, 332)
	testing.expect_value(t, EVIDENCE_TIMED_BYTES, 344)

	for ms in ([]u64{0, 1, 9223372036854775807}) {
		timed := plain
		timed.observed, timed.observed_ms = true, ms
		size, tc := evidence_bytes(timed, &out)
		testing.expect_value(t, size, EVIDENCE_TIMED_BYTES)
		testing.expect(t, tc != legacy_commit)
		got, gc, ok := evidence_decode(out[:size])
		testing.expect(t, ok && got == timed && gc == tc)
		for i in 0 ..< size {
			bad := out
			bad[i] ~= 1
			_, _, accepted := evidence_decode(bad[:size])
			testing.expect(t, !accepted)
		}
		// Neither a truncation nor trailing bytes decode.
		_, _, ok = evidence_decode(out[:size - 1])
		testing.expect(t, !ok)
		_, _, ok = evidence_decode(out[:EVIDENCE_BYTES])
		testing.expect(t, !ok)
		longer: [EVIDENCE_TIMED_BYTES + 1]u8
		copy(longer[:], out[:])
		_, _, ok = evidence_decode(longer[:])
		testing.expect(t, !ok)
	}
	over := plain
	over.observed, over.observed_ms = true, 9223372036854775808
	size, _ := evidence_bytes(over, &out)
	testing.expect_value(t, size, 0)
}

// A tag or a time outside the grammar is refused even with a valid commitment.
@(test)
evidence_time_suffix_rejects_bad_tag_and_range :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	e := mon_entry(h, c, 2)
	e.observed, e.observed_ms = true, 5
	out: [EVIDENCE_TIMED_BYTES]u8
	size, _ := evidence_bytes(e, &out)
	testing.expect_value(t, size, EVIDENCE_TIMED_BYTES)
	bad_tag := out
	bad_tag[EVIDENCE_BODY] = 2
	sum := hash_bytes(bad_tag[:EVIDENCE_TIMED_BODY])
	copy(bad_tag[EVIDENCE_TIMED_BODY:], sum[:])
	_, _, ok := evidence_decode(bad_tag[:])
	testing.expect(t, !ok)
	too_late := out
	too_late[EVIDENCE_TIMED_BODY - 1] = 0x80
	sum = hash_bytes(too_late[:EVIDENCE_TIMED_BODY])
	copy(too_late[EVIDENCE_TIMED_BODY:], sum[:])
	_, _, ok = evidence_decode(too_late[:])
	testing.expect(t, !ok)
}

// Mixed chains keep the maximum of the observed entries in any order.
@(test)
chain_folds_observed_time_across_mixed_entries :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	times := [?]struct {
		observed: bool,
		ms:       u64,
		want:     u64,
		present:  bool,
	}{{false, 0, 0, false}, {true, 0, 0, true}, {true, 900, 900, true}, {false, 0, 900, true}, {true, 100, 900, true}}
	for row, i in times {
		e := mon_entry(h, c, u64(i + 2))
		e.observed, e.observed_ms = row.observed, row.ms
		out: [EVIDENCE_TIMED_BYTES]u8
		_, commit := evidence_bytes(e, &out)
		testing.expect_value(t, chain_accept(&c, e, commit, e.digest), Chain_Reason.None)
		testing.expect_value(t, c.observed, row.present)
		testing.expect_value(t, c.observed_ms, row.want)
	}
}

// A logged entry keeps the size of its layout under its own version. Legacy
// versions never select a companion and unknown versions never decode.
@(test)
logged_evidence_has_distinct_exact_versions :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	for timed in ([]bool{false, true}) {
		e := mon_entry(h, c, 2)
		e.observed, e.observed_ms = timed, 5 if timed else 0
		plain, logged: [EVIDENCE_TIMED_BYTES]u8
		pn, pc := evidence_bytes(e, &plain)
		e.logged = true
		ln, lc := evidence_bytes(e, &logged)
		testing.expect_value(t, ln, pn)
		testing.expect(t, lc != pc)
		testing.expect_value(t, plain[8], u8(EVIDENCE_TIMED_VERSION if timed else MONITOR_VERSION))
		testing.expect_value(t, logged[8], u8(EVIDENCE_LOGGED_TIMED_VERSION if timed else EVIDENCE_LOGGED_VERSION))
		got, gc, ok := evidence_decode(logged[:ln])
		testing.expect(t, ok && got == e && gc == lc && got.logged)
		old, _, old_ok := evidence_decode(plain[:pn])
		testing.expect(t, old_ok && !old.logged)
		// The other layout's version and an unknown one are refused even when
		// the commitment is recomputed.
		body := EVIDENCE_TIMED_BODY if timed else EVIDENCE_BODY
		other_layout := u8(EVIDENCE_LOGGED_VERSION if timed else EVIDENCE_LOGGED_TIMED_VERSION)
		for version in ([]u8{0, other_layout, 5, 255}) {
			bad := logged
			bad[8] = version
			sum := hash_bytes(bad[:body])
			copy(bad[body:], sum[:])
			_, _, accepted := evidence_decode(bad[:ln])
			testing.expect(t, !accepted)
		}
	}
}
