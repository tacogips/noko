// An external, offline consumer of the durable route decisions. It uses only the
// public API of odin/modelswitch and odin/runhost: the profile table, the typed
// route mapping, the grant grammar, the sealed manifest and the one-use start
// right. No file, process or network is touched. One line is printed per check
// so the harness can compare both build modes byte for byte.
package main

import "core:fmt"
import ms "../../../odin/modelswitch"
import runhost "../../../odin/runhost"
import rs "../../../odin/runstate"

MODELS := [?]string{"openai/model-one", "model-one", "model-one", "model-one", "model-one"}

grant :: proc(id: ms.Profile_ID, model: string, digest: u8) -> runhost.Profile_Grant {
	d: [32]u8
	for i in 0 ..< len(d) {
		d[i] = digest
	}
	return {id = id, executable = "/x/launcher", exe_digest = d, working_dir = "/x/work", private_root = "/x/root", model = model}
}

main :: proc() {
	first := int(ms.Profile_ID.Pi_Rpc)
	for k in 0 ..< len(MODELS) {
		id := ms.Profile_ID(first + k)
		spec, sok := ms.profile_spec(id)
		route, rok := runhost.profile_adapter_route(id)
		_, empty_ok := runhost.profile_model_resolve(id, "")
		model, mok := runhost.profile_model_resolve(id, MODELS[k])
		_, grok := runhost.profile_grant_route(id)
		fmt.println(spec.id, sok, rok, route, empty_ok, mok, model, grok)
	}
	// Fixed profiles take no supplied model and are never protocol routes.
	for id in ([?]ms.Profile_ID{.Claude, .Codex, .Agy}) {
		_, protocol := runhost.profile_adapter_route(id)
		_, supplied := runhost.profile_model_resolve(id, "x")
		_, fixed := runhost.profile_model_resolve(id, "")
		fmt.println(id, protocol, supplied, fixed)
	}

	// A sealed manifest of three protocol profiles round-trips and authorizes exactly.
	ids := [?]ms.Profile_ID{.Kiro_Acp, .Pi_Rpc, .Muse_Acp}
	cat, cok := ms.catalog_make(ids[:], .Kiro_Acp)
	fps: [ms.MAX_PROFILES][32]u8
	models: [ms.MAX_PROFILES]string
	grants: [ms.MAX_PROFILES]runhost.Profile_Grant
	for i in 0 ..< int(cat.count) {
		model := MODELS[int(cat.ids[i]) - first]
		grants[i] = grant(cat.ids[i], model, 3)
		fp, fok := runhost.profile_fingerprint(grants[i])
		fps[i], models[i] = fp, model
		_ = fok
	}
	man, mok := runhost.profile_manifest_make_models(cat, fps[:3], models[:3])
	buf: [runhost.PROFILE_MANIFEST_MAX]u8
	n := runhost.profile_manifest_encode(man, buf[:])
	back, dok := runhost.profile_manifest_decode(buf[:n])
	fmt.println("manifest", cok, mok, n > 0, dok, back == man, string(buf[:8]))
	fmt.println("authorizes", runhost.profile_manifest_authorizes(&man, .Kiro_Acp, grants[:3]))
	fmt.println("other default", runhost.profile_manifest_authorizes(&man, .Pi_Rpc, grants[:3]))
	changed := grants
	changed[0].model = "model-two"
	fmt.println("other model", runhost.profile_manifest_authorizes(&man, .Kiro_Acp, changed[:3]))
	changed = grants
	changed[1].exe_digest[0] = 9
	fmt.println("other executable", runhost.profile_manifest_authorizes(&man, .Kiro_Acp, changed[:3]))
	fmt.println("short set", runhost.profile_manifest_authorizes(&man, .Kiro_Acp, grants[:2]))
	buf[3] ~= 1
	_, bad := runhost.profile_manifest_decode(buf[:n])
	fmt.println("tampered magic", bad)
	buf[3] ~= 1
	buf[n - 1] ~= 1
	_, bad = runhost.profile_manifest_decode(buf[:n])
	fmt.println("tampered digest", bad)

	// The one-use start right is consumed once and never reused.
	key := rs.Key{identity = rs.Identity{run_id = 1}}
	right := runhost.Right{key = key, dispatch_revision = 1, present = true}
	obs := runhost.Start_Observation {
		live_key = key, has_live = true, dispatch_revision = 1, owner_ok = true, has_authority = true,
		clock_ok = true, remaining_ok = true,
	}
	fmt.println("start", runhost.consume_start(&right, obs))
	fmt.println("reuse", runhost.consume_start(&right, obs))
	right = runhost.Right{key = key, dispatch_revision = 1, present = true}
	obs.has_authority = false
	fmt.println("no grant", runhost.consume_start(&right, obs))

	// The grant grammar. Strings borrow this argv.
	good := []string {
		"--store", "/r", "--run-id", "7", "--authorize-launch", "--workdir", "/w", "--default-profile", "muse-acp",
		"--profile", "muse-acp", "/x/m", "/p/m", "--grant-model", "model-one", "/f.json",
	}
	req, kind := runhost.parse("run", good)
	fmt.println("parse", kind, req.profile_mode, req.profile_count, req.profiles[0].model)
	no_model := []string {
		"--store", "/r", "--run-id", "7", "--authorize-launch", "--workdir", "/w", "--default-profile", "muse-acp",
		"--profile", "muse-acp", "/x/m", "/p/m", "/f.json",
	}
	_, kind = runhost.parse("run", no_model)
	fmt.println("parse no model", kind)
	no_authority := []string {
		"--store", "/r", "--run-id", "7", "--workdir", "/w", "--default-profile", "muse-acp",
		"--profile", "muse-acp", "/x/m", "/p/m", "--grant-model", "model-one", "/f.json",
	}
	_, kind = runhost.parse("run", no_authority)
	fmt.println("parse no authority", kind)
}
