#+test
package runhost

import ms "../modelswitch"
import rs "../runstate"
import "core:crypto/sha2"
import "core:testing"

@(private)
pgrant :: proc(id: ms.Profile_ID) -> Profile_Grant {
	g := Profile_Grant{id = id, executable = "/bin/x", exe_digest = {0 = 1, 1 = 2, 2 = 3}, working_dir = "/w", private_root = "/w/p"}
	#partial switch id {
	case .Claude: g.model = "fake-claude-1"
	case .Codex: g.model = "fake-codex-1"
	case .Agy: g.model = "fake/agy@1"
	}
	return g
}

@(private)
all_manifest :: proc(default: ms.Profile_ID) -> (Profile_Manifest, [3]Profile_Grant) {
	c, _ := ms.catalog_make({.Claude, .Codex, .Agy}, default)
	grants: [3]Profile_Grant
	fps: [3][32]u8
	models: [3]string
	for i in 0 ..< 3 {
		grants[i] = pgrant(c.ids[i])
		fps[i], _ = profile_fingerprint(grants[i])
		models[i] = grants[i].model
	}
	m, _ := profile_manifest_make_models(c, fps[:], models[:])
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
	m1, ok := profile_manifest_make_models(c1, [][32]u8{fp}, []string{"fake/agy@1"})
	testing.expect(t, ok, "single entry")
	buf: [PROFILE_MANIFEST_MAX]u8
	n := profile_manifest_encode(m1, buf[:])
	_, dok := profile_manifest_decode(buf[:n])
	testing.expect(t, dok, "one entry decodes")
	_, ok = profile_manifest_make_models(c1, [][32]u8{fp, fp}, []string{"fake/agy@1"})
	testing.expect(t, !ok, "fingerprint count must match the catalog")
	_, ok = profile_manifest_make_models({}, {}, {})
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
		"--profile", "claude", "/bin/c", "/w/h", "--grant-model", "m", "--profile", "codex", "/bin/x", "/w/x", "--grant-model", "m",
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
	// A resume may omit the model of a fixed profile, a new run may not.
	bare := []string{
		"--authorize-launch", "--workdir", "/w", "--default-profile", "claude",
		"--profile", "claude", "/bin/c", "/w/h", "--profile", "codex", "/bin/x", "/w/x",
	}
	again, rk := parse("resume", join(base, bare))
	testing.expect(t, rk == .Ok && again.profiles[0].model == "" && again.profiles[1].model == "")
	_, rk = parse("run", join(base, bare, []string{"/f.json"}))
	testing.expect_value(t, rk, Parse_Kind.Usage)
	bad := [?][]string {
		join(base, grant), // run without FILE
		join(base, grant, []string{"/f.json", "/g.json"}),
		join(base, []string{"--authorize-launch", "--workdir", "/w", "--profile", "claude", "/b", "/h", "--grant-model", "m", "/f"}), // no default
		join(base, []string{"--authorize-launch", "--workdir", "/w", "--default-profile", "codex", "--profile", "claude", "/b", "/h", "--grant-model", "m", "/f"}), // default not a member
		join(base, grant, []string{"--profile", "codex", "/b", "/h", "--grant-model", "m", "/f"}), // duplicate ID
		join(base, grant, []string{"--claude", "/b", "/f"}), // mixed legacy
		join(base, grant, []string{"--allow-model", "m", "/f"}),
		join(base, grant, []string{"--profile", "gpt", "/b", "/h", "--grant-model", "m", "/f"}), // unknown ID
		join(base, grant, []string{"--default-profile", "codex", "/f"}), // repeated default
		join(base, grant, []string{"--workdir", "/v", "/f"}),
		join(base, []string{"--workdir", "/w", "--default-profile", "claude", "--profile", "claude", "/b", "/h", "--grant-model", "m", "/f"}), // no authorize
		join(base, []string{"--authorize-launch", "--workdir", "/w", "--default-profile", "claude", "--profile", "claude", "/b", "/f"}), // missing root
		join(base, []string{"--authorize-launch", "--workdir", "w", "--default-profile", "claude", "--profile", "claude", "/b", "/h", "--grant-model", "m", "/f"}), // relative
		join(base, []string{"--authorize-launch", "--workdir", "/w/../x", "--default-profile", "claude", "--profile", "claude", "/b", "/h", "--grant-model", "m", "/f"}),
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
	unknown := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--profile", LEGACY}
	_, kind = parse_model_request("set", unknown)
	testing.expect_value(t, kind, Parse_Kind.Usage)
	current := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--profile", "fixture-current-a"}
	_, kind = parse_model_request("set", current)
	testing.expect_value(t, kind, Parse_Kind.Usage)
	dup := []string{"--store", "/s", "--run-id", "7", "--if-revision", "0", "--step", "a", "--profile", "agy", "--profile", "codex"}
	_, kind = parse_model_request("set", dup)
	testing.expect_value(t, kind, Parse_Kind.Usage)
	inspect := []string{"--store", "/s", "--run-id", "7", "--profile", "agy"}
	_, kind = parse_model_request("inspect", inspect)
	testing.expect_value(t, kind, Parse_Kind.Usage)
}

// A sealed one-entry manifest written from literal bytes, independent of the
// production encoder.
@(private)
literal_manifest :: proc(id, adapter, effort: u8, model: string, fp: [32]u8, out: []u8, magic := "NOKOPRF1") -> int {
	n := copy(out, magic)
	out[n] = 1
	out[n + 1] = id
	out[n + 2] = id
	out[n + 3] = adapter
	out[n + 4] = effort
	n += 5
	put_le(out[n:n + 4], u64(len(model)))
	n += 4
	n += copy(out[n:], model)
	seal := fp
	n += copy(out[n:], seal[:])
	digest := sha256(out[:n])
	n += copy(out[n:], digest[:])
	return n
}

// A synthetic stand-in for the earlier model. The digest was computed outside
// the package (SHA-256 of the name); production keeps its own pin.
@(private)
LEGACY :: "fixture-legacy-01"
@(private)
LEGACY_SHA256 :: "22fd8898daa36537815784e8d30f304adbc504a81713ebae8ca73a0c188d74c1"

// The production parser with the synthetic digest, strict and inspecting.
@(private)
legacy_decode :: proc(data: []u8) -> (Profile_Manifest, bool) {
	parsed, ok := profile_manifest_parse(data, false, LEGACY_SHA256)
	return parsed.manifest, ok
}

@(private)
legacy_inspect :: proc(data: []u8) -> (Profile_Inspection, bool) {
	return profile_manifest_parse(data, true, LEGACY_SHA256)
}

@(test)
test_historical_claude_digest_is_pinned :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		string(HISTORICAL_CLAUDE_MODEL_SHA256),
		"c13e66682022f86247ee30b2336ba8d28a498e2b2f683b85dd5290315ceb7949",
	)
	// The synthetic name is not the pinned model: without the test digest its
	// version 1 record stays launchable through both public-path decoders.
	fp: [32]u8 = {0 = 4}
	buf: [PROFILE_MANIFEST_MAX]u8
	n := literal_manifest(1, 1, 1, LEGACY, fp, buf[:])
	_, strict := profile_manifest_decode(buf[:n])
	view, inspected := profile_manifest_inspect(buf[:n])
	testing.expect(t, strict && inspected && !view.historical[0], "not the production pin")
}

@(test)
test_historical_claude_model_is_inspect_only :: proc(t: ^testing.T) {
	fp: [32]u8 = {0 = 4, 31 = 9}
	buf: [PROFILE_MANIFEST_MAX]u8

	n := literal_manifest(1, 1, 1, LEGACY, fp, buf[:])
	_, ok := legacy_decode(buf[:n])
	testing.expect(t, !ok, "the earlier model never decodes for launch")
	old, iok := legacy_inspect(buf[:n])
	testing.expect(t, iok && old.historical[0], "the earlier model stays readable")
	testing.expect(t, old.manifest.fps[0] == fp, "sealed bytes are kept")

	n = literal_manifest(1, 1, 1, "fake-claude-1", fp, buf[:])
	m, dok := legacy_decode(buf[:n])
	testing.expect(t, dok, "the current model decodes")
	now, nok := legacy_inspect(buf[:n])
	testing.expect(t, nok && !now.historical[0] && now.manifest == m, "current evidence is not historical")
	encoded: [PROFILE_MANIFEST_MAX]u8
	en := profile_manifest_encode(m, encoded[:])
	testing.expect(t, string(encoded[:en]) == string(buf[:n]), "exact current encoding")

	// Only that exact version 1 Claude slot is historical. Any other recorded
	// model, and any recorded model of another slot, stays launchable.
	Row :: struct {
		id, adapter, effort: u8,
		model:               string,
	}
	kept := [?]Row {
		{1, 1, 1, "fixture-legacy-02"},
		{1, 1, 1, "fixture-legacy-01-medium"},
		{1, 1, 1, "fixture-legacy-0"},
		{2, 2, 1, LEGACY},
		{3, 3, 0, LEGACY},
	}
	for r in kept {
		n = literal_manifest(r.id, r.adapter, r.effort, r.model, fp, buf[:])
		got, strict := legacy_decode(buf[:n])
		old_view, inspected := legacy_inspect(buf[:n])
		testing.expectf(t, strict && inspected && !old_view.historical[0], "kept %v", r)
		model, mok := profile_manifest_model(&got, 0)
		testing.expectf(t, mok && model == r.model, "recorded model %v", r)
	}
	// Version 2 has no historical slot.
	n = literal_manifest(1, 1, 1, LEGACY, fp, buf[:], "NOKOPRF2")
	v2, v2ok := legacy_decode(buf[:n])
	testing.expect(t, v2ok && v2.version == 2, "version 2 launches the recorded model")
	v2n := profile_manifest_encode(v2, encoded[:])
	testing.expect(t, string(encoded[:v2n]) == string(buf[:n]), "exact version 2 encoding")
	bad := [?]Row {
		{1, 1, 1, "bad model"},
		{1, 1, 1, ""},
		{2, 2, 1, "a b"},
		{1, 1, 0, LEGACY},
		{1, 2, 1, LEGACY},
	}
	for r in bad {
		n = literal_manifest(r.id, r.adapter, r.effort, r.model, fp, buf[:])
		_, strict := legacy_decode(buf[:n])
		_, inspected := legacy_inspect(buf[:n])
		testing.expectf(t, !strict && !inspected, "refused tuple %v", r)
	}
	n = literal_manifest(1, 1, 1, LEGACY, fp, buf[:])
	_, cut := legacy_inspect(buf[:n - 1])
	testing.expect(t, !cut, "truncated")
	buf[n] = 0
	_, long := legacy_inspect(buf[:n + 1])
	testing.expect(t, !long, "trailing byte")
	buf[n - 1] ~= 1
	_, sum := legacy_inspect(buf[:n])
	testing.expect(t, !sum, "bad digest")
}

// The launch fingerprint framing written out with literal model names.
@(private)
literal_claude_fingerprint :: proc(model: string) -> (fp: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("noko-launch-profile-v1"))
	exe: [32]u8 = {0 = 1, 1 = 2, 2 = 3}
	route := [2]u8{1, 1}
	fields := [?]string {
		string(route[:]), model, "claude",
		"deny-all/no-tools/fresh-turn/private-child/empty-env", "/bin/x", string(exe[:]), "/w", "/w/p",
	}
	for field in fields {
		size: [4]u8
		put_le(size[:], u64(len(field)))
		sha2.update(&ctx, size[:])
		sha2.update(&ctx, transmute([]u8)field)
	}
	sha2.final(&ctx, fp[:])
	return
}

@(test)
test_fingerprint_binds_the_claude_model :: proc(t: ^testing.T) {
	current := literal_claude_fingerprint("fake-claude-1")
	earlier := literal_claude_fingerprint(LEGACY)
	got, ok := profile_fingerprint(pgrant(.Claude))
	testing.expect(t, ok && got == current, "current fingerprint")
	testing.expect(t, got != earlier, "an earlier fingerprint differs")

	// Well-formed current bytes with the earlier fingerprint grant nothing.
	buf: [PROFILE_MANIFEST_MAX]u8
	grants := []Profile_Grant{pgrant(.Claude)}
	n := literal_manifest(1, 1, 1, "fake-claude-1", earlier, buf[:])
	stale, sok := legacy_decode(buf[:n])
	testing.expect(t, sok && !profile_manifest_authorizes(&stale, .Claude, grants), "stale fingerprint")
	n = literal_manifest(1, 1, 1, "fake-claude-1", current, buf[:])
	fresh, fok := legacy_decode(buf[:n])
	testing.expect(t, fok && profile_manifest_authorizes(&fresh, .Claude, grants), "current grant")
}

// Joins the entries of two sealed one-entry manifests in the given order under
// a fresh trailing digest. Each entry sits between 10 header bytes and a 32
// byte digest.
@(private)
literal_pair :: proc(first, second, out: []u8) -> int {
	n := copy(out, "NOKOPRF1")
	out[n] = 2
	out[n + 1] = 1
	n += 2
	n += copy(out[n:], first[10:len(first) - 32])
	n += copy(out[n:], second[10:len(second) - 32])
	digest := sha256(out[:n])
	n += copy(out[n:], digest[:])
	return n
}

@(test)
test_historical_inspection_keeps_canonical_order :: proc(t: ^testing.T) {
	fp: [32]u8 = {0 = 4}
	a, b, buf: [PROFILE_MANIFEST_MAX]u8
	an := literal_manifest(1, 1, 1, LEGACY, fp, a[:])
	bn := literal_manifest(2, 2, 1, "fake-codex-1", fp, b[:])

	n := literal_pair(a[:an], b[:bn], buf[:])
	_, strict := legacy_decode(buf[:n])
	old, ok := legacy_inspect(buf[:n])
	testing.expect(t, !strict && ok && old.historical[0] && !old.historical[1], "ordered pair")

	n = literal_pair(b[:bn], a[:an], buf[:])
	_, strict = legacy_decode(buf[:n])
	_, ok = legacy_inspect(buf[:n])
	testing.expect(t, !strict && !ok, "reordered entries")
}

@(test)
profile_model_of_256_bytes_round_trips :: proc(t: ^testing.T) {
	long: [256]u8
	for &b in long {b = 'm'}
	long[0], long[1] = 'v', '/'
	c, _ := ms.catalog_make({.Claude}, .Claude)
	g := pgrant(.Claude)
	g.model = string(long[:])
	fp, fok := profile_fingerprint(g)
	testing.expect(t, fok)
	fps := [1][32]u8{fp}
	models := [1]string{g.model}
	m, ok := profile_manifest_make_models(c, fps[:], models[:])
	testing.expect(t, ok)
	encoded: [PROFILE_MANIFEST_MAX]u8
	n := profile_manifest_encode(m, encoded[:])
	got, dok := profile_manifest_decode(encoded[:n])
	testing.expect(t, n > 256 && dok, "decodes")
	model, mok := profile_manifest_model(&got, 0)
	testing.expect(t, mok && len(model) == 256 && model == string(long[:]), "256 equal bytes")

	other := long
	other[255] = 'n'
	g.model = string(other[:])
	changed, cok := profile_fingerprint(g)
	testing.expect(t, cok && changed != fp, "the last byte is bound")
}
