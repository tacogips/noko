#+test
package runhost

import rs "../runstate"
import "core:testing"

@(private = "file")
coord :: proc(auth: u8, id: string, seq: i64) -> Catalog_Coord {
	c := Catalog_Coord{id = id, sequence = seq}
	for i in 0 ..< 16 {c.authority[i] = auth}
	return c
}

@(private = "file")
build :: proc(kind: Binding_Kind, c: Catalog_Coord, revision, instance: [32]u8) -> [BINDING_BYTES]u8 {
	boot := arr16(1)
	fp := arr32(5)
	h := rs.Header{identity = {run_id = 7, definition = revision}, limit = 10, start_ms = 100, deadline_ms = 1000}
	base := policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	h.identity.policy, _ = catalog_policy_digest(kind, c, revision, instance, base)
	bytes, _ := build_binding_catalog(kind, h, boot, fp)
	return bytes
}

@(test)
catalog_snapshot_round_trips_and_requires_exact_eof :: proc(t: ^testing.T) {
	buf: [CATALOG_SNAPSHOT_MAX]u8
	n, ok := catalog_snapshot_encode(coord(3, "flow.v1", 9), &buf)
	testing.expect(t, ok && n == 16 + 1 + 7 + 8)
	testing.expect(t, buf[16] == 7 && buf[n - 1] == 9 && buf[n - 2] == 0)
	c, dok := catalog_snapshot_decode(buf[:n])
	testing.expect(t, dok && c.id == "flow.v1" && c.sequence == 9 && c.authority[0] == 3)
	_, short := catalog_snapshot_decode(buf[:n - 1])
	testing.expect(t, !short)
	extra: [CATALOG_SNAPSHOT_MAX]u8
	copy(extra[:], buf[:n])
	_, long := catalog_snapshot_decode(extra[:n + 1])
	testing.expect(t, !long)
}

@(test)
catalog_snapshot_rejects_invalid_coordinates :: proc(t: ^testing.T) {
	buf: [CATALOG_SNAPSHOT_MAX]u8
	_, a := catalog_snapshot_encode(coord(1, "", 1), &buf)
	_, b := catalog_snapshot_encode(coord(1, "-lead", 1), &buf)
	_, c := catalog_snapshot_encode(coord(1, "a..b", 1), &buf)
	_, d := catalog_snapshot_encode(coord(1, "ok", 0), &buf)
	_, e := catalog_snapshot_encode(coord(1, "ok", -4), &buf)
	testing.expect(t, !a && !b && !c && !d && !e)
	n, _ := catalog_snapshot_encode(coord(1, "ok", 1), &buf)
	buf[n - 1] = 0
	_, zero := catalog_snapshot_decode(buf[:n])
	testing.expect(t, !zero)
	n, _ = catalog_snapshot_encode(coord(1, "ok", 1), &buf)
	buf[n - 8] = 0x80
	_, neg := catalog_snapshot_decode(buf[:n])
	testing.expect(t, !neg)
	n, _ = catalog_snapshot_encode(coord(1, "ok", 1), &buf)
	buf[16] = 0
	_, noid := catalog_snapshot_decode(buf[:n])
	testing.expect(t, !noid)
}

@(test)
catalog_magics_are_distinct_and_unknown_to_older_readers :: proc(t: ^testing.T) {
	c := coord(2, "flow", 4)
	rev, inst := arr32(1), arr32(2)
	a, m, p := build(.Ordinary, c, rev, inst), build(.Model, c, rev, inst), build(.Profile, c, rev, inst)
	testing.expect(t, a != m && m != p && a != p)
	testing.expect(t, catalog_binding_kind(a[:]) == .Ordinary)
	testing.expect(t, catalog_binding_kind(m[:]) == .Model)
	testing.expect(t, catalog_binding_kind(p[:]) == .Profile)
	// Existing readers classify these as invalid and so refuse them.
	k, v := binding_class(a[:])
	testing.expect(t, k == .Invalid && v == .Invalid)
	_, dok := decode_binding_info(a[:])
	testing.expect(t, !dok)
	legacy, _ := build_binding(rs.Header{identity = {run_id = 1}, limit = 1}, arr16(1), arr32(5))
	testing.expect(t, catalog_binding_kind(legacy[:]) == .Invalid)
}

@(test)
catalog_policy_binds_every_coordinate :: proc(t: ^testing.T) {
	c := coord(2, "flow", 4)
	rev, inst := arr32(1), arr32(2)
	bytes := build(.Ordinary, c, rev, inst)
	snap: [CATALOG_SNAPSHOT_MAX]u8
	n, _ := catalog_snapshot_encode(c, &snap)
	testing.expect(t, catalog_binding_policy_ok(bytes[:], snap[:n], rev, inst))
	// Each retained coordinate alone breaks the policy.
	other: [CATALOG_SNAPSHOT_MAX]u8
	for variant in ([?]Catalog_Coord{coord(3, "flow", 4), coord(2, "flow2", 4), coord(2, "flow", 5)}) {
		on, _ := catalog_snapshot_encode(variant, &other)
		testing.expect(t, !catalog_binding_policy_ok(bytes[:], other[:on], rev, inst))
	}
	testing.expect(t, !catalog_binding_policy_ok(bytes[:], snap[:n], arr32(9), inst))
	testing.expect(t, !catalog_binding_policy_ok(bytes[:], snap[:n], rev, arr32(9)))
	testing.expect(t, !catalog_binding_policy_ok(bytes[:], snap[:n - 1], rev, inst))
	// A different kind never reinterprets the same policy.
	crossed := bytes
	copy(crossed[:8], BINDING_MAGIC_CATALOG_MODEL)
	testing.expect(t, !catalog_binding_policy_ok(crossed[:], snap[:n], rev, inst))
	// A plan policy over the same values is never a catalog policy.
	plan := bytes
	copy(plan[:8], BINDING_MAGIC_PLAN)
	testing.expect(t, !catalog_binding_policy_ok(plan[:], snap[:n], rev, inst))
	// The same bytes at another sequence or authority commit another policy.
	base := arr32(5)
	d1, _ := catalog_policy_digest(.Ordinary, coord(2, "flow", 4), rev, inst, base)
	d2, _ := catalog_policy_digest(.Ordinary, coord(2, "flow", 5), rev, inst, base)
	d3, _ := catalog_policy_digest(.Ordinary, coord(9, "flow", 4), rev, inst, base)
	testing.expect(t, d1 != d2 && d1 != d3 && d2 != d3)
	_, bad := catalog_policy_digest(.Invalid, c, rev, inst, base)
	testing.expect(t, !bad)
}
