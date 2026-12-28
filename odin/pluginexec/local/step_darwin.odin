#+build darwin
// The target of a plugin workflow step: which installed action an id names and
// the exact facts that seal it (docs/migration/noko-plugin-steps.md 7.2).
// Reading creates nothing and starts nothing.
package pluginexec_local

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import px ".."
import reg "../../pluginregistry"

// Zero holds nothing. Do not copy. Release with destroy_step_target.
Step_Target :: struct {
	facts:         px.Step_Facts,
	program:       string, // the installed file
	config, state: string, // STORE/config/PLUGIN and STORE/state/PLUGIN
	digest:        [32]u8,
	trust:         Step_Trust,
	// lifetime: every string and slice above lives in arena.
	arena:         ^mem.Dynamic_Arena, // allocated with allocator, its blocks too
	allocator:     mem.Allocator,
}

// Registry authority and confinement facts observed at admission. Trust is
// excluded from the target digest and must be compared independently.
Step_Trust :: struct {
	tiered:  bool,
	tier:    reg.Tier,
	backend: px.Backend,
}

@(private)
STEP_BLOCK_BYTES :: 4096
@(private)
STEP_OUT_OF_BAND_BYTES :: 1024

@(private)
Step_Candidate :: struct {
	at:     int, // index into the opened manifests
	action: ^px.Action, // lifetime: the arena of that manifest
}

// Destroys the arena, frees it with t.allocator and zeroes t^. Safe on a zero
// target.
destroy_step_target :: proc(t: ^Step_Target) {
	if t.arena != nil {
		mem.dynamic_arena_destroy(t.arena)
		free(t.arena, t.allocator)
	}
	t^ = {}
}

// Reads both stores and creates nothing. env.cwd is the project directory.
// After a refusal target is zero. The caller's target must hold nothing.
resolve_step :: proc(env: Env, want: px.Step_Want, target: ^Step_Target, allocator: mem.Allocator) -> px.Step_Refusal {
	target^ = {}
	// Noko never provides these plugins.
	if strings.has_prefix(want.id, "kaiba/") {return .Missing}
	// Everything the store helpers allocate is scratch and never reaches the
	// caller's allocator: a failed text there could read as an absent store.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return .Memory}
	defer virtual.arena_destroy(&scratch)
	context.allocator = virtual.arena_allocator(&scratch)
	return resolve_scratch(env, want, target, allocator)
}

// context.allocator is the scratch arena. Every manifest opened here is
// destroyed before the return.
@(private)
resolve_scratch :: proc(env: Env, want: px.Step_Want, target: ^Step_Target, allocator: mem.Allocator) -> px.Step_Refusal {
	home_root, home_ok := store_root(env.home)
	work_root, work_ok := store_root(env.cwd)
	if !home_ok || !work_ok {return .Store}
	set: Store_Set
	switch load_stores(home_root, work_root, &set, env.fault) {
	case .Ok:
	case .Unsafe: return .Store
	case .Lost: return .Memory
	}

	opened := make([dynamic]Admitted)
	defer for &admitted in opened {px.destroy_manifest(&admitted.manifest)}

	matching := make([dynamic]Step_Candidate) // enabled, commitments met
	id_matches, disabled_matches := 0, false
	for &store in stores_of(&set) {
		for &record in store.document.records {
			admitted, parsed, lost := admit(&store, &record)
			if lost {return .Memory}
			if !parsed {
				// It could hide a second match.
				if record.enabled {return .Changed}
				continue
			}
			if _, err := append(&opened, admitted); err != nil {
				px.destroy_manifest(&admitted.manifest)
				return .Memory
			}
			at := len(opened) - 1
			if record.enabled && (!admitted.digest_ok || admitted.manifest.id != record.id) {return .Changed}
			for &action in opened[at].manifest.actions {
				if !px.step_matches(want.id, record.id, &action) {continue}
				id_matches += 1
				if want.version != "" && opened[at].manifest.version != want.version {continue}
				if want.integrity != "" && record.digest != want.integrity {continue}
				if !record.enabled {
					disabled_matches = true
					continue
				}
				if _, err := append(&matching, Step_Candidate{at, &action}); err != nil {return .Memory}
			}
		}
	}
	if len(matching) > 1 {return .Ambiguous}
	if len(matching) == 0 {
		if disabled_matches {return .Disabled}
		return .Version if id_matches > 0 else .Missing
	}
	chosen := opened[matching[0].at]
	action := matching[0].action
	required, known := px.required_tier(action.host_scopes, false)
	if !known {return .Untrusted}
	data, pin := pinned_executable(chosen, action.executable, env.fault)
	if pin == .Lost {return .Memory}
	if refusal := px.step_admit(action, launch_facts(chosen, required, pin == .Pinned)); refusal != .None {
		return refusal
	}
	found := px.Step_Facts {
		store             = chosen.store.root,
		plugin            = chosen.record.id,
		action            = action.name,
		version           = chosen.manifest.version,
		root              = chosen.record.root_path,
		executable        = action.executable,
		manifest_digest   = chosen.record.digest,
		executable_digest = hex_of(data),
		args              = action.args,
		timeout_seconds   = action.confine.timeout_seconds,
	}
	refusal := keep_step(found, target, allocator)
	if refusal == .None {
		target.trust = {chosen.record.tiered, chosen.record.tier, action.confine.backend}
	}
	return refusal
}

@(private)
keep_text :: proc(out: ^string, text: string, a: mem.Allocator) -> bool {
	if text == "" {
		out^ = ""
		return true
	}
	copied, err := strings.clone(text, a)
	if err != nil {return false}
	out^ = copied
	return true
}

@(private)
keep_facts :: proc(t: ^Step_Target, f: px.Step_Facts) -> bool {
	a := mem.dynamic_arena_allocator(t.arena)
	out := &t.facts
	keep_text(&out.store, f.store, a) or_return
	keep_text(&out.plugin, f.plugin, a) or_return
	keep_text(&out.action, f.action, a) or_return
	keep_text(&out.version, f.version, a) or_return
	keep_text(&out.root, f.root, a) or_return
	keep_text(&out.executable, f.executable, a) or_return
	keep_text(&out.manifest_digest, f.manifest_digest, a) or_return
	keep_text(&out.executable_digest, f.executable_digest, a) or_return
	out.timeout_seconds = f.timeout_seconds
	args, err := make([]string, len(f.args), a)
	if err != nil {return false}
	for arg, i in f.args {keep_text(&args[i], arg, a) or_return}
	out.args = args
	keep_text(&t.program, join(f.root, f.executable), a) or_return
	keep_text(&t.config, join(f.store, "config", f.plugin), a) or_return
	return keep_text(&t.state, join(f.store, "state", f.plugin), a)
}

// Builds the target in a local value and publishes it once.
@(private)
keep_step :: proc(found: px.Step_Facts, target: ^Step_Target, allocator: mem.Allocator) -> px.Step_Refusal {
	built := Step_Target{allocator = allocator}
	arena, err := new(mem.Dynamic_Arena, allocator)
	if err != nil {return .Memory}
	mem.dynamic_arena_init(arena, allocator, allocator, block_size = STEP_BLOCK_BYTES, out_band_size = STEP_OUT_OF_BAND_BYTES)
	built.arena = arena
	if !keep_facts(&built, found) {
		destroy_step_target(&built)
		return .Memory
	}
	built.digest = px.step_digest(built.facts)
	target^ = built
	return .None
}

// Creates the two private folders when absent. Only for a start.
prepare_step_storage :: proc(t: ^Step_Target) -> bool {
	if t.arena == nil {return false}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return false}
	defer virtual.arena_destroy(&scratch)
	context.allocator = virtual.arena_allocator(&scratch)
	for leaf in ([2]string{t.config, t.state}) {
		parent := leaf[:strings.last_index_byte(leaf, '/')]
		if !private_dir(parent) || !private_dir(leaf) {return false}
	}
	return true
}
