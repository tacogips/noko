package modelswitch

import "core:testing"

@(test)
test_protocol_profiles_extend_the_closed_table_without_renumbering :: proc(t: ^testing.T) {
	testing.expect_value(t, u8(Profile_ID.Claude), u8(1))
	testing.expect_value(t, u8(Profile_ID.Codex), u8(2))
	testing.expect_value(t, u8(Profile_ID.Agy), u8(3))
	testing.expect_value(t, u8(Profile_ID.Pi_Rpc), u8(4))
	testing.expect_value(t, u8(Profile_ID.Cursor_Acp), u8(5))
	testing.expect_value(t, u8(Profile_ID.Kiro_Acp), u8(6))
	testing.expect_value(t, u8(Profile_ID.OpenCode_Acp), u8(7))
	testing.expect_value(t, u8(Profile_ID.Muse_Acp), u8(8))
	names := [?]string{"pi-rpc", "cursor-acp", "kiro-acp", "opencode-acp", "muse-acp"}
	for name, i in names {
		id, ok := profile_parse(name)
		testing.expect(t, ok && u8(id) == u8(4 + i), "name maps to its tag")
		spec, sok := profile_spec(id)
		testing.expect(
			t,
			sok && spec.id == name && spec.model == "" && spec.explicit_model && spec.effort == .Unset,
			"explicit tuple",
		)
	}
	for id in ([?]Profile_ID{.Claude, .Codex, .Agy}) {
		spec, _ := profile_spec(id)
		testing.expect(t, !spec.explicit_model && spec.model != "", "legacy tuples stay fixed")
	}
	_, ok := profile_parse("PI-RPC")
	testing.expect(t, !ok, "case sensitive")
	_, ok = profile_parse("pi")
	testing.expect(t, !ok, "sentinel is not an ID")
}

@(test)
test_catalog_accepts_protocol_ids_in_canonical_order_and_rejects_raw_tags :: proc(t: ^testing.T) {
	c, ok := catalog_make({.Muse_Acp, .Claude, .Pi_Rpc}, .Muse_Acp)
	testing.expect(t, ok && c.count == 3, "three members")
	testing.expect_value(t, c.ids[0], Profile_ID.Claude)
	testing.expect_value(t, c.ids[1], Profile_ID.Pi_Rpc)
	testing.expect_value(t, c.ids[2], Profile_ID.Muse_Acp)
	testing.expect(t, catalog_valid(c), "valid")
	tgt, found := catalog_target(c, .Muse_Acp)
	testing.expect(t, found && tgt == .Third, "slot of a high ID is its position")
	_, ok = catalog_make({.Claude}, .Pi_Rpc)
	testing.expect(t, !ok, "default must be a member")
	_, ok = catalog_make({Profile_ID(9)}, Profile_ID(9))
	testing.expect(t, !ok, "tag above the last ID")
	_, ok = catalog_make({Profile_ID(255)}, Profile_ID(255))
	testing.expect(t, !ok, "raw tag is checked before indexing")
	bad := c
	bad.ids[2] = Profile_ID(9)
	testing.expect(t, !catalog_valid(bad), "stored raw tag")
	testing.expect(t, !profile_id_known(0) && profile_id_known(8) && !profile_id_known(9), "known range")
}
