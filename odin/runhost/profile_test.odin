package runhost

import ms "../modelswitch"
import rs "../runstate"
import "core:testing"

@(private)
pgrant :: proc(id: ms.Profile_ID) -> Profile_Grant {
	return Profile_Grant{id = id, executable = "/bin/x", exe_digest = {0 = 1, 1 = 2, 2 = 3}, working_dir = "/w", private_root = "/w/p"}
}

@(private)
all_manifest :: proc(default: ms.Profile_ID) -> (Profile_Manifest, [3]Profile_Grant) {
	c, _ := ms.catalog_make({.Claude, .Codex, .Agy}, default)
	grants: [3]Profile_Grant
	fps: [3][32]u8
	for i in 0 ..< 3 {
		grants[i] = pgrant(c.ids[i])
		fps[i], _ = profile_fingerprint(grants[i])
	}
	m, _ := profile_manifest_make(c, fps[:])
	return m, grants
}

@(test)
test_profile_fingerprint_binds_every_field :: proc(t: ^testing.T) {
	base := pgrant(.Codex)
	fp0, _ := profile_fingerprint(base)
	variants: [6]Profile_Grant
	for i in 0 ..< 6 {
		variants[i] = base
	}
	variants[0].id = .Claude
	variants[1].executable = "/bin/y"
	variants[2].exe_digest = {0 = 9}
	variants[3].working_dir = "/v"
	variants[4].private_root = "/w/q"
	variants[5].id = .Agy
	for v, i in variants {
		fp, ok := profile_fingerprint(v)
		testing.expect(t, ok, "fingerprint")
		testing.expectf(t, fp != fp0, "variant %d must change the fingerprint", i)
	}
	// Length framing: moving a byte across adjacent fields changes the digest.
	a := base
	a.working_dir = "/ab"
	a.private_root = "/c"
	b := base
	b.working_dir = "/a"
	b.private_root = "/bc"
	fa, _ := profile_fingerprint(a)
	fb, _ := profile_fingerprint(b)
	testing.expect(t, fa != fb, "framing")
	_, ok := profile_fingerprint(Profile_Grant{id = .None, executable = "/x", working_dir = "/w", private_root = "/p"})
	testing.expect(t, !ok, "unknown profile")
}

@(test)
test_profile_manifest_roundtrip_and_tamper :: proc(t: ^testing.T) {
	m, grants := all_manifest(.Codex)
	buf: [PROFILE_MANIFEST_MAX]u8
	n := profile_manifest_encode(m, buf[:])
	testing.expect(t, n > 0, "encode")
	got, ok := profile_manifest_decode(buf[:n])
	testing.expect(t, ok, "decode")
	testing.expect(t, got == m, "round trip")
	testing.expect(t, profile_manifest_authorizes(&got, .Codex, grants[:]), "authorizes")
	// Wrong default, missing entry, changed executable content: all refused.
	testing.expect(t, !profile_manifest_authorizes(&got, .Claude, grants[:]), "wrong default")
	testing.expect(t, !profile_manifest_authorizes(&got, .Codex, grants[:2]), "missing entry")
	changed := grants
	changed[2].exe_digest = {0 = 7}
	testing.expect(t, !profile_manifest_authorizes(&got, .Codex, changed[:]), "replaced binary")
	// Any single-byte flip fails the trailing digest or the closed table.
	for i in 0 ..< n {
		tampered := buf
		tampered[i] ~= 1
		_, tok := profile_manifest_decode(tampered[:n])
		testing.expectf(t, !tok, "flip at %d", i)
	}
	// The commitment is domain separated from the legacy manifest commitment.
	testing.expect(t, profile_manifest_commitment(buf[:n]) != manifest_commitment(buf[:n]), "domains")
	// Legacy bytes never decode as a profile manifest and vice versa.
	_, lok := manifest_decode(buf[:n])
	testing.expect(t, !lok, "profile bytes are not a legacy manifest")
}

@(test)
test_profile_manifest_rejects_noncanonical_catalogs :: proc(t: ^testing.T) {
	c1, _ := ms.catalog_make({.Agy}, .Agy)
	fp, _ := profile_fingerprint(pgrant(.Agy))
	m1, ok := profile_manifest_make(c1, [][32]u8{fp})
	testing.expect(t, ok, "single entry")
	buf: [PROFILE_MANIFEST_MAX]u8
	n := profile_manifest_encode(m1, buf[:])
	_, dok := profile_manifest_decode(buf[:n])
	testing.expect(t, dok, "one entry decodes")
	_, ok = profile_manifest_make(c1, [][32]u8{fp, fp})
	testing.expect(t, !ok, "fingerprint count must match the catalog")
	_, ok = profile_manifest_make({}, {})
	testing.expect(t, !ok, "empty catalog")
}

@(private)
hist_identity :: proc() -> rs.Identity {
	return rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
}

@(test)
test_profile_history_roundtrip_and_refusals :: proc(t: ^testing.T) {
	m, _ := all_manifest(.Claude)
	c := m.catalog
	plan: ms.Mask
	for i in u32(0) ..< 4 {
		ms.mask_set(&plan, i)
	}
	h, _ := ms.profile_history(c)
	only01: ms.Mask
	ms.mask_set(&only01, 0)
	ms.mask_set(&only01, 1)
	codex, _ := ms.catalog_target(c, .Codex)
	h2, r := ms.propose_profile(h, c, 0, only01, codex, 5, {0 = 5}, plan, false)
	testing.expect_value(t, r.outcome, ms.Outcome.Appended)
	buf: [PROFILE_HISTORY_MAX]u8
	n := profile_history_encode(hist_identity(), c, h2, buf[:])
	testing.expect(t, n > 0, "encode")
	got, ok := profile_history_decode(buf[:n], hist_identity(), c, plan)
	testing.expect(t, ok, "decode")
	testing.expect(t, got == h2, "round trip")
	// A legacy history image never decodes as a profile history.
	lbuf: [HISTORY_MAX]u8
	ln := history_encode(hist_identity(), ms.History{}, lbuf[:])
	_, lok := profile_history_decode(lbuf[:ln], hist_identity(), c, plan)
	testing.expect(t, !lok, "legacy magic")
	// Wrong run, a mask outside the plan and a target outside a smaller
	// catalog are all refused.
	other := hist_identity()
	other.run_id = 8
	_, wok := profile_history_decode(buf[:n], other, c, plan)
	testing.expect(t, !wok, "other run")
	small: ms.Mask
	ms.mask_set(&small, 0)
	_, sok := profile_history_decode(buf[:n], hist_identity(), c, small)
	testing.expect(t, !sok, "mask outside plan")
	c2, _ := ms.catalog_make({.Claude, .Agy}, .Claude)
	_, cok := profile_history_decode(buf[:n], hist_identity(), c2, plan)
	testing.expect(t, !cok, "target outside catalog")
	// Every byte flip is refused (hash, framing or rule).
	for i in 0 ..< n {
		tampered := buf
		tampered[i] ~= 1
		_, tok := profile_history_decode(tampered[:n], hist_identity(), c, plan)
		testing.expectf(t, !tok, "flip at %d", i)
	}
}

@(test)
test_profile_parse_grammar :: proc(t: ^testing.T) {
	base := []string{"--store", "/s", "--run-id", "7"}
	grant := []string{
		"--authorize-launch", "--workdir", "/w", "--default-profile", "claude",
		"--profile", "claude", "/bin/c", "/w/h", "--profile", "codex", "/bin/x", "/w/x",
	}
	join :: proc(parts: ..[]string) -> []string {
		out := make([dynamic]string, context.temp_allocator)
		for p in parts {
			append(&out, ..p)
		}
		return out[:]
	}
	req, kind := parse("run", join(base, []string{"--max-steps", "9"}, grant, []string{"/f.json"}))
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect(t, req.profile_mode && !req.has_grant, "profile mode only")
	testing.expect_value(t, req.profile_count, 2)
	testing.expect_value(t, req.max_steps, u32(9))
	testing.expect_value(t, req.file, "/f.json")
	testing.expect_value(t, req.catalog.default, ms.Profile_ID.Claude)
	_, kind = parse("resume", join(base, grant))
	testing.expect_value(t, kind, Parse_Kind.Ok)
	bad := [?][]string {
		join(base, grant), // run without FILE
		join(base, grant, []string{"/f.json", "/g.json"}),
		join(base, []string{"--authorize-launch", "--workdir", "/w", "--profile", "claude", "/b", "/h", "/f"}), // no default
		join(base, []string{"--authorize-launch", "--workdir", "/w", "--default-profile", "codex", "--profile", "claude", "/b", "/h", "/f"}), // default not a member
		join(base, grant, []string{"--profile", "codex", "/b", "/h", "/f"}), // duplicate ID
		join(base, grant, []string{"--claude", "/b", "/f"}), // mixed legacy
		join(base, grant, []string{"--allow-model", "m", "/f"}),
		join(base, grant, []string{"--profile", "gpt", "/b", "/h", "/f"}), // unknown ID
		join(base, grant, []string{"--default-profile", "codex", "/f"}), // repeated default
		join(base, grant, []string{"--workdir", "/v", "/f"}),
		join(base, []string{"--workdir", "/w", "--default-profile", "claude", "--profile", "claude", "/b", "/h", "/f"}), // no authorize
		join(base, []string{"--authorize-launch", "--workdir", "/w", "--default-profile", "claude", "--profile", "claude", "/b", "/f"}), // missing root
		join(base, []string{"--authorize-launch", "--workdir", "w", "--default-profile", "claude", "--profile", "claude", "/b", "/h", "/f"}), // relative
		join(base, []string{"--authorize-launch", "--workdir", "/w/../x", "--default-profile", "claude", "--profile", "claude", "/b", "/h", "/f"}),
	}
	for args, i in bad {
		_, k := parse("run", args)
		testing.expectf(t, k == .Usage, "bad grant %d must be usage", i)
	}
	// Resume takes no operand, budget or help.
	_, k := parse("resume", join(base, grant, []string{"/f"}))
	testing.expect_value(t, k, Parse_Kind.Usage)
	_, k = parse("resume", join(base, grant, []string{"--max-steps", "3"}))
	testing.expect_value(t, k, Parse_Kind.Usage)
	// A profile token never reaches the legacy grammar and vice versa.
	_, k = parse("run", join(base, []string{"--authorize-launch", "--claude", "/b", "--workdir", "/w", "--home", "/h", "/f"}))
	testing.expect_value(t, k, Parse_Kind.Ok)
}

@(test)
test_profile_model_set_parse :: proc(t: ^testing.T) {
	ok_args := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--step", "b", "--profile", "agy"}
	req, kind := parse_model_request("set", ok_args)
	testing.expect_value(t, kind, Parse_Kind.Ok)
	testing.expect_value(t, req.profile, ms.Profile_ID.Agy)
	testing.expect_value(t, req.step_count, 2)
	both := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--profile", "agy", "--model", "m"}
	_, kind = parse_model_request("set", both)
	testing.expect_value(t, kind, Parse_Kind.Usage)
	neither := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a"}
	_, kind = parse_model_request("set", neither)
	testing.expect_value(t, kind, Parse_Kind.Usage)
	unknown := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--profile", "claude-sonnet-5-5"}
	_, kind = parse_model_request("set", unknown)
	testing.expect_value(t, kind, Parse_Kind.Usage)
	dup := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--profile", "agy", "--profile", "codex"}
	_, kind = parse_model_request("set", dup)
	testing.expect_value(t, kind, Parse_Kind.Usage)
	inspect := []string{"--store", "/s", "--run-id", "7", "--profile", "agy"}
	_, kind = parse_model_request("inspect", inspect)
	testing.expect_value(t, kind, Parse_Kind.Usage)
}
