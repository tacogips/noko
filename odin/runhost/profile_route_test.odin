#+test
package runhost

import "../adapter"
import fr "../flowrun"
import ms "../modelswitch"
import "core:testing"

@(private)
protocol_ids :: [5]ms.Profile_ID{.Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}

@(private)
good_model :: proc(id: ms.Profile_ID, variant: int) -> string {
	if id == .Pi_Rpc {
		return "openrouter/model-a" if variant == 0 else "openrouter/model-b"
	}
	return "model-a" if variant == 0 else "model-b"
}

@(test)
test_every_protocol_profile_maps_to_its_typed_adapter_route :: proc(t: ^testing.T) {
	want := [5]adapter.Route{.Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}
	grant := [5]fr.Grant_Route{.Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp}
	for id, i in protocol_ids {
		route, ok := profile_adapter_route(id)
		testing.expect(t, ok && route == want[i], "adapter route")
		gr, gok := profile_grant_route(id)
		testing.expect(t, gok && gr == grant[i], "grant route")
		back, bok := fr.grant_adapter_route(gr)
		testing.expect(t, bok && back == route, "flowrun and runhost agree")
	}
	for id in ([?]ms.Profile_ID{.Claude, .Codex, .Agy, .None}) {
		_, ok := profile_adapter_route(id)
		testing.expect(t, !ok, "legacy and unknown IDs have no protocol route")
	}
	g, gok := profile_grant_route(.Codex)
	testing.expect(t, gok && g == .Codex, "codex unchanged")
	_, gok = fr.grant_adapter_route(.Claude_Code)
	testing.expect(t, !gok, "zero value is legacy Claude only")
}

@(test)
test_explicit_model_resolution_has_no_default_and_uses_the_adapter_grammar :: proc(t: ^testing.T) {
	for id in protocol_ids {
		_, ok := profile_model_resolve(id, "")
		testing.expect(t, !ok, "an explicit profile never invents a model")
		// A route's own word is an ordinary name. Pi needs a slash.
		#partial switch id {
		case .Pi_Rpc:
			_, ok = profile_model_resolve(id, "pi")
			testing.expect(t, !ok, "no slash")
		case .Muse_Acp:
			_, ok = profile_model_resolve(id, "muse")
			testing.expect(t, ok, "muse is a name")
		case .OpenCode_Acp:
			_, ok = profile_model_resolve(id, "opencode")
			testing.expect(t, ok, "opencode is a name")
		}
		for variant in 0 ..< 2 {
			m := good_model(id, variant)
			got, gok := profile_model_resolve(id, m)
			testing.expect(t, gok && got == m, "valid choice is kept verbatim")
		}
		_, ok = profile_model_resolve(id, "bad model")
		testing.expect(t, !ok, "space")
		_, ok = profile_model_resolve(id, "a/b/c")
		testing.expect(t, ok, "two slashes")
		long := [fr.MAX_MODEL_BYTES + 1]u8{}
		for i in 0 ..< len(long) {
			long[i] = 'a'
		}
		_, ok = profile_model_resolve(id, string(long[:]))
		testing.expect(t, !ok, "over the bound")
	}
	_, ok := profile_model_resolve(.Pi_Rpc, "single")
	testing.expect(t, !ok, "pi requires a slash")
	_, ok = profile_model_resolve(.Cursor_Acp, "vendor/model")
	testing.expect(t, ok, "acp allows one slash")
	for id in ([?]ms.Profile_ID{.Claude, .Codex, .Agy}) {
		_, ok = profile_model_resolve(id, "")
		testing.expect(t, !ok, "no profile invents a model")
		m, mok := profile_model_resolve(id, "fake-model.1:x-2")
		testing.expect(t, mok && m == "fake-model.1:x-2", "a supplied model is kept verbatim")
		_, ok = profile_model_resolve(id, "bad model")
		testing.expect(t, !ok, "space")
	}
	_, ok = profile_model_resolve(.Claude, "vend/fake@1")
	testing.expect(t, ok, "Claude takes any visible text")
	_, ok = profile_model_resolve(.Claude, "vend fake")
	testing.expect(t, !ok, "but no space")
	_, ok = profile_model_resolve(.Agy, "vend/fake@1:free[x]")
	testing.expect(t, ok, "Antigravity takes any visible text")
}

@(private)
proto_grant :: proc(id: ms.Profile_ID, variant: int) -> Profile_Grant {
	g := pgrant(id)
	g.model = good_model(id, variant)
	g.private_root = "/p"
	return g
}

@(test)
test_fingerprint_binds_the_actual_model_and_route :: proc(t: ^testing.T) {
	seen: map[[32]u8]bool
	defer delete(seen)
	for id in protocol_ids {
		a, aok := profile_fingerprint(proto_grant(id, 0))
		b, bok := profile_fingerprint(proto_grant(id, 1))
		testing.expect(t, aok && bok && a != b, "two models differ")
		testing.expect(t, !(a in seen) && !(b in seen), "routes differ")
		seen[a] = true
		seen[b] = true
		bare := pgrant(id)
		_, ok := profile_fingerprint(bare)
		testing.expect(t, !ok, "a protocol grant without a model has no fingerprint")
	}
	fixed := pgrant(.Codex)
	fixed.model = ""
	_, ok := profile_fingerprint(fixed)
	testing.expect(t, !ok, "a fixed profile without a model has no fingerprint")
}

@(private)
mixed_manifest :: proc(variant: int) -> (Profile_Manifest, [3]Profile_Grant, bool) {
	c, _ := ms.catalog_make({.Muse_Acp, .Claude, .Pi_Rpc}, .Pi_Rpc)
	grants: [3]Profile_Grant
	fps: [3][32]u8
	models: [3]string
	for i in 0 ..< 3 {
		grants[i] = proto_grant(c.ids[i], variant) if c.ids[i] != .Claude else pgrant(.Claude)
		fp, ok := profile_fingerprint(grants[i])
		if !ok {
			return {}, {}, false
		}
		fps[i] = fp
		models[i] = grants[i].model
	}
	m, ok := profile_manifest_make_models(c, fps[:], models[:])
	return m, grants, ok
}

@(test)
test_protocol_manifest_roundtrips_and_authorizes_only_the_exact_set :: proc(t: ^testing.T) {
	m, grants, ok := mixed_manifest(0)
	testing.expect(t, ok, "make")
	buf: [PROFILE_MANIFEST_MAX]u8
	n := profile_manifest_encode(m, buf[:])
	testing.expect(t, n > 0, "encode")
	got, dok := profile_manifest_decode(buf[:n])
	testing.expect(t, dok && got == m, "round trip")
	model, mok := profile_manifest_model(&got, 1)
	testing.expect(t, mok && model == "openrouter/model-a", "sealed model of the pi slot")
	testing.expect(t, profile_manifest_authorizes(&got, .Pi_Rpc, grants[:]), "exact grant")
	reordered := [3]Profile_Grant{grants[2], grants[0], grants[1]}
	testing.expect(t, profile_manifest_authorizes(&got, .Pi_Rpc, reordered[:]), "order of the set is free")
	testing.expect(t, !profile_manifest_authorizes(&got, .Muse_Acp, grants[:]), "different default")
	for i in 0 ..< 3 {
		swapped := grants
		if grants[i].id != .Claude {
			swapped[i].model = good_model(grants[i].id, 1)
			testing.expect(t, !profile_manifest_authorizes(&got, .Pi_Rpc, swapped[:]), "different model")
		}
		changed := grants
		changed[i].exe_digest = {0 = 9}
		testing.expect(t, !profile_manifest_authorizes(&got, .Pi_Rpc, changed[:]), "replaced executable")
		moved := grants
		moved[i].private_root = "/q"
		testing.expect(t, !profile_manifest_authorizes(&got, .Pi_Rpc, moved[:]), "different root")
	}
	// Every single-byte flip fails the digest or the closed table.
	for i in 0 ..< n {
		tampered := buf
		tampered[i] ~= 1
		_, tok := profile_manifest_decode(tampered[:n])
		testing.expectf(t, !tok, "flip at %d", i)
	}
	for cut in 0 ..< n {
		_, tok := profile_manifest_decode(buf[:cut])
		testing.expectf(t, !tok, "truncated at %d", cut)
	}
	// The two models of one slot seal distinct commitments.
	other, _, _ := mixed_manifest(1)
	buf2: [PROFILE_MANIFEST_MAX]u8
	n2 := profile_manifest_encode(other, buf2[:])
	testing.expect(t, profile_manifest_commitment(buf[:n]) != profile_manifest_commitment(buf2[:n2]), "commitments")
}

@(test)
test_legacy_manifest_encoding_is_byte_stable :: proc(t: ^testing.T) {
	m, grants := all_manifest(.Codex)
	buf: [PROFILE_MANIFEST_MAX]u8
	n := profile_manifest_encode(m, buf[:])
	// 8 magic, count, default, then three fixed entries and the digest. New
	// records are version 2; version 1 bytes are covered by literal fixtures.
	expect := 8 + 2 + 3 * (3 + 4 + 32) + len("fake-claude-1") + len("fake-codex-1") + len("fake/agy@1") + 32
	testing.expect_value(t, n, expect)
	testing.expect_value(t, string(buf[:8]), "NOKOPRF2")
	testing.expect_value(t, buf[8], u8(3))
	testing.expect_value(t, buf[9], u8(ms.Profile_ID.Codex))
	testing.expect_value(t, buf[10], u8(ms.Profile_ID.Claude))
	testing.expect_value(t, buf[11], u8(ms.Adapter_Kind.Claude_Code))
	testing.expect(t, profile_manifest_authorizes(&m, .Codex, grants[:]), "authorizes")
}

@(test)
test_manifest_decode_rejects_hostile_explicit_entries :: proc(t: ^testing.T) {
	m, _, _ := mixed_manifest(0)
	buf: [PROFILE_MANIFEST_MAX]u8
	n := profile_manifest_encode(m, buf[:])
	testing.expect(t, n > 0, "encode")
	// Rebuild with a model the adapter grammar refuses, then reseal the digest
	// so only the closed table can reject it.
	bad := m
	copy(bad.models[1][:], "pi")
	bad.model_lens[1] = 2
	nb := profile_manifest_encode(bad, buf[:])
	_, ok := profile_manifest_decode(buf[:nb])
	testing.expect(t, !ok, "sentinel model refused even with a valid digest")
	empty := m
	empty.model_lens[1] = 0
	testing.expect_value(t, profile_manifest_encode(empty, buf[:]), 0)
	unknown := m
	unknown.catalog.ids[2] = ms.Profile_ID(9)
	testing.expect_value(t, profile_manifest_encode(unknown, buf[:]), 0)
}

@(test)
test_parse_grant_model_grammar_and_refusals :: proc(t: ^testing.T) {
	base := []string{"--store", "/r", "--run-id", "7", "--authorize-launch", "--workdir", "/w"}
	good := make([dynamic]string, context.temp_allocator)
	append(&good, ..base)
	append(&good, "--default-profile", "pi-rpc", "--profile", "pi-rpc", "/x/pi", "/p/pi", "--grant-model", "openrouter/m")
	append(&good, "--profile", "cursor-acp", "/x/cu", "/p/cu", "--grant-model", "cursor-m", "/f.json")
	req, kind := parse_request("run", good[:])
	testing.expect(t, kind == .Ok && req.profile_mode && req.profile_count == 2, "two protocol grants parse")
	testing.expect_value(t, req.profiles[0].model, "openrouter/m")
	testing.expect_value(t, req.profiles[1].model, "cursor-m")
	testing.expect_value(t, req.catalog.default, ms.Profile_ID.Pi_Rpc)

	refuse :: proc(t: ^testing.T, label: string, parts: ..[]string) {
		all := make([dynamic]string, context.temp_allocator)
		for p in parts {
			append(&all, ..p)
		}
		_, k := parse_request("run", all[:])
		testing.expectf(t, k == .Usage, "%s must be a usage error", label)
	}
	pre := []string{"--store", "/r", "--run-id", "7", "--authorize-launch", "--workdir", "/w", "--default-profile", "kiro-acp"}
	refuse(t, "missing model grant", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "/f.json"})
	refuse(t, "missing value", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model"})
	refuse(t, "repeated", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model", "m", "--grant-model", "n", "/f.json"})
	refuse(t, "detached", pre, []string{"--grant-model", "m", "--profile", "kiro-acp", "/x/k", "/p/k", "/f.json"})
	claude := []string{"--store", "/r", "--run-id", "7", "--authorize-launch", "--workdir", "/w", "--default-profile", "claude"}
	refuse(t, "new fixed run without a model", claude, []string{"--profile", "claude", "/x/c", "/p/c", "/f.json"})
	refuse(t, "bad model on a fixed profile", claude, []string{"--profile", "claude", "/x/c", "/p/c", "--grant-model", "vend fake", "/f.json"})
	refuse(t, "sentinel", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model", "m", "--profile", "opencode-acp", "/x/o", "/p/o", "--grant-model", "open code", "/f.json"})
	refuse(t, "pi without slash", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model", "m", "--profile", "pi-rpc", "/x/p", "/p/p", "--grant-model", "noslash", "/f.json"})
	refuse(t, "bad characters", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model", "m x", "/f.json"})
	refuse(t, "duplicate id with another model", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model", "m", "--profile", "kiro-acp", "/x/k2", "/p/k2", "--grant-model", "n", "/f.json"})
	refuse(t, "legacy model flag", pre, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model", "m", "--model", "m", "/f.json"})
	refuse(t, "non-member default", []string{"--store", "/r", "--run-id", "7", "--authorize-launch", "--workdir", "/w", "--default-profile", "muse-acp"}, []string{"--profile", "kiro-acp", "/x/k", "/p/k", "--grant-model", "m", "/f.json"})
	refuse(t, "four entries", pre, []string{"--profile", "kiro-acp", "/x/1", "/p/1", "--grant-model", "m", "--profile", "pi-rpc", "/x/2", "/p/2", "--grant-model", "a/b", "--profile", "muse-acp", "/x/3", "/p/3", "--grant-model", "m", "--profile", "cursor-acp", "/x/4", "/p/4", "--grant-model", "m", "/f.json"})
}
