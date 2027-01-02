#+test
package controlsession

import "core:testing"

@(private = "file")
good :: proc() -> Rerun_Tuple {
	t := Rerun_Tuple{parent = 7, child = 8, revision = 12, step = "review"}
	t.grant[0], t.grant[31] = 0xaa, 0x55
	return t
}

@(private = "file")
all_facts :: Rerun_Facts{source_verified = true, child_free = true, authority_live = true}

@(private = "file")
ready :: proc(c: ^Control) -> bool {
	return cs_rerun_init(c, 3, good()) && cs_reserve(c, 3) && cs_dispatch(c, 3)
}

@(test)
test_rerun_admits_three_equal_tuples :: proc(t: ^testing.T) {
	c: Control
	testing.expect(t, ready(&c))
	testing.expect(t, cs_rerun_admit(&c, 3, good(), good(), good(), all_facts))
	testing.expect_value(t, c.admissions, u8(1))
	testing.expect(t, cs_invariant(&c))
	testing.expect(t, !cs_rerun_admit(&c, 3, good(), good(), good(), all_facts), "a second admission is impossible")
}

@(test)
test_rerun_refuses_each_binding :: proc(t: ^testing.T) {
	cases := [8]struct{ name: string, which: int }{
		{"requested parent", 0}, {"requested child", 1}, {"observed revision", 2}, {"observed step", 3},
		{"observed grant", 4}, {"requested step", 5}, {"observed parent", 6}, {"authorized child", 7},
	}
	for k in cases {
		c: Control
		testing.expect(t, ready(&c), k.name)
		req, obs := good(), good()
		auth := good()
		switch k.which {
		case 0: req.parent = 9
		case 1: req.child = 9
		case 2: obs.revision = 11
		case 3: obs.step = "other"
		case 4: obs.grant[5] = 1
		case 5: req.step = "other"
		case 6: obs.parent = 9
		case 7: auth.child = 9
		}
		before := c
		testing.expect(t, !cs_rerun_admit(&c, 3, req, auth, obs, all_facts), k.name)
		testing.expect(t, c == before, k.name)
	}
}

@(test)
test_rerun_refuses_missing_facts_and_bad_generation :: proc(t: ^testing.T) {
	for k in 0 ..< 3 {
		c: Control
		testing.expect(t, ready(&c))
		f := all_facts
		switch k {
		case 0: f.source_verified = false
		case 1: f.child_free = false
		case 2: f.authority_live = false
		}
		testing.expect(t, !cs_rerun_admit(&c, 3, good(), good(), good(), f))
		testing.expect_value(t, c.admissions, u8(0))
	}
	c: Control
	testing.expect(t, ready(&c))
	testing.expect(t, !cs_rerun_admit(&c, 4, good(), good(), good(), all_facts), "foreign generation")
	testing.expect(t, cs_retire(&c))
	testing.expect(t, !cs_rerun_admit(&c, 3, good(), good(), good(), all_facts), "retired")
	other: Control
	testing.expect(t, cs_init(&other, .Resume, 3, 12) && cs_reserve(&other, 3) && cs_dispatch(&other, 3))
	testing.expect(t, !cs_rerun_admit(&other, 3, good(), good(), good(), all_facts), "a control scope is not a rerun")
}

@(test)
test_rerun_tuple_bounds :: proc(t: ^testing.T) {
	c: Control
	bad := good()
	bad.child = bad.parent
	testing.expect(t, !cs_rerun_init(&c, 1, bad), "equal ids")
	bad = good()
	bad.revision = 0
	testing.expect(t, !cs_rerun_init(&c, 1, bad), "zero revision")
	bad.revision = 0x1_0000_0000
	testing.expect(t, !cs_rerun_init(&c, 1, bad), "overflow revision")
	bad.revision = 0xffff_ffff
	testing.expect(t, cs_rerun_init(&c, 1, bad), "maximum revision")
	bad = good()
	bad.step = ""
	testing.expect(t, !cs_rerun_init(&c, 1, bad), "empty step")
	testing.expect(t, !cs_rerun_init(&c, 0, good()), "zero generation")
}

@(test)
test_rerun_ambiguous_settlement_never_replies :: proc(t: ^testing.T) {
	c: Control
	testing.expect(t, ready(&c))
	testing.expect(t, cs_rerun_admit(&c, 3, good(), good(), good(), all_facts))
	testing.expect(t, cs_rerun_settle(&c, 3, false, true), "published but unconfirmed closes")
	testing.expect_value(t, c.settlements, u8(0))
	testing.expect(t, !cs_reply(&c, 3))
	testing.expect(t, !cs_rerun_settle(&c, 3, true, true), "no second settlement")
	testing.expect(t, cs_invariant(&c))
}

@(test)
test_rerun_id_slot_keeps_its_size :: proc(t: ^testing.T) {
	slot: [RERUN_ID_SLOT]u8
	testing.expect(t, cs_fill_id_slot(slot[:], 8))
	testing.expect_value(t, string(slot[:3]), `"8"`)
	for b in slot[3:] { testing.expect_value(t, b, u8(' ')) }
	testing.expect(t, cs_fill_id_slot(slot[:], 0xffff_ffff_ffff_ffff))
	testing.expect_value(t, string(slot[:]), `"18446744073709551615"`)
	testing.expect(t, !cs_fill_id_slot(slot[:], 0), "zero is not an id")
	testing.expect(t, !cs_fill_id_slot(slot[:5], 8), "short slot")
}
