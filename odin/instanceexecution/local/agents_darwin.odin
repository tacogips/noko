#+build darwin
package instance_local

import "core:fmt"
import "core:mem"
import "../../agentaccess"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import patch "../../instancepatch"
import host "../../instancehost"
import ms "../../modelswitch"
import rh "../../runhost"

SETTINGS_ARENA :: host.SETTINGS_ARENA

// Tokens of a launch grant: the run grammar takes 32 with its four fixed ones
// and the file.
GRANT_TOKENS :: 27

apply_settings :: proc(
	source: []u8, document: string, has_environment: bool, allocator: mem.Allocator,
) -> (host.Applied, string) {
	return host.apply_settings(source, document, has_environment, allocator)
}

// Pure argv decoding of everything after [--wait]. The strings of the result
// borrow argv. The placeholders for the store, run and file are never opened.
launch_parse :: proc(rest: []string) -> (req: rh.Request, ok: bool) {
	if len(rest) == 0 || len(rest) > GRANT_TOKENS { return }
	for token in rest {
		switch token {
		case "--help", "--store", "--run-id", "--allow-model", "--wait": return
		}
	}
	argv: [GRANT_TOKENS + 5]string
	argv[0], argv[1], argv[2], argv[3] = "--store", "/run", "--run-id", "1"
	n := 4 + copy(argv[4:], rest)
	argv[n] = "/plan.json"
	parsed, kind := rh.parse("run", argv[:n + 1])
	if kind != .Ok || parsed.op != .Run || parsed.file != "/plan.json" || parsed.has_grant == parsed.profile_mode ||
	   parsed.pause_uncertain || parsed.durable_window || parsed.allow_model != "" || parsed.progress.enabled ||
	   parsed.prompt != {} || parsed.has_snapshot || parsed.inputs.n_pairs != 0 || parsed.inputs.n_dependencies != 0 {
		return
	}
	return parsed, true
}

// The backend spelling, grant route and effort rule of one profile. The ACP
// Cursor profile is not the cursor-cli-agent driver, so it has no spelling.
@(private = "file")
instance_profile_route :: proc(id: ms.Profile_ID) -> (backend: string, route: fr.Grant_Route, kind: patch.Grant_Kind, ok: bool) {
	switch id {
	case .Claude: return "claude-code-agent", .Claude_Code, .Medium_Profile, true
	case .Codex: return "codex-agent", .Codex, .Medium_Profile, true
	case .Agy: return "antigravity-agent", .Antigravity, .Plain_Profile, true
	case .Pi_Rpc: return "pi-rpc-agent", .Pi_Rpc, .Plain_Profile, true
	case .Cursor_Acp: return "", .Cursor_Acp, .Plain_Profile, true
	case .Kiro_Acp: return "kiro-acp-agent", .Kiro_Acp, .Plain_Profile, true
	case .OpenCode_Acp: return "opencode-acp-agent", .OpenCode_Acp, .Plain_Profile, true
	case .Muse_Acp: return "muse-acp-agent", .Muse_Acp, .Plain_Profile, true
	case .None:
	}
	return "", {}, {}, false
}

@(private = "file")
instance_access_refusal :: proc(plan: ^fp.Plan, route: fr.Grant_Route) -> string {
	grant := fr.Grant{route = route}
	r := local.access_refusal(plan, &grant)
	if !r.refused { return "" }
	// The node id borrows the plan and is not printed.
	return fmt.tprintf("AccessUnsupported: %s %s", r.route, agentaccess.name(r.level))
}

// Match the applied plan with the grant and set the model and effort on launch.
// A model written to the grant borrows argv or arena.
launch_fit :: proc(applied: []u8, document: string, launch: ^rh.Request, arena: mem.Allocator, every_profile := false) -> (refusal: string) {
	settings, fault := patch.decode(document, false, arena)
	if fault != .None { return host.settings_fault_name(fault) }
	plan, _, problem := host.compile_settings_plan(applied, context.allocator)
	defer fp.release(&plan)
	if problem != "" { return problem }

	offer := patch.Offer{backend = "claude-code-agent", kind = .Legacy_Claude, model = launch.grant.model}
	if launch.profile_mode {
		found := false
		for profile in launch.profiles[:launch.profile_count] {
			if profile.id != launch.catalog.default { continue }
			backend, _, kind, ok := instance_profile_route(profile.id)
			if !ok { return "LaunchRefused: denied" }
			offer, found = {backend = backend, model = profile.model, kind = kind}, true
		}
		if !found { return "LaunchRefused: denied" }
	}
	if settings.working_directory != "" {
		granted := launch.workdir if launch.profile_mode else launch.grant.working_dir
		if settings.working_directory != granted { return "NodeSettingConflict: workingDirectory" }
	}
	choice, resolved := patch.resolve(&plan, &settings, offer)
	if resolved != .None { return host.settings_fault_name(resolved) }
	if !launch.profile_mode {
		launch.grant.model, launch.grant.effort_medium = choice.model, choice.effort_medium
		grant := launch.grant
		if !fr.grant_valid(&grant) { return "LaunchRefused: denied" }
		return instance_access_refusal(&plan, .Claude_Code)
	}
	// Every sealed route must express the access, because a model switch can
	// later move a step to any of them.
	for profile in launch.profiles[:launch.profile_count] {
		backend, route, kind, ok := instance_profile_route(profile.id)
		if !ok { return "LaunchRefused: denied" }
		if every_profile && profile.id != launch.catalog.default {
			_, member_fault := patch.resolve(&plan, &settings, {backend, profile.model, kind})
			if member_fault != .None {return host.settings_fault_name(member_fault)}
		}
		if why := instance_access_refusal(&plan, route); why != "" { return why }
	}
	return ""
}
