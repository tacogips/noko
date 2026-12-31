#+build darwin
package main

// Agent workflows of `noko instance reload|run`
// (docs/migration/noko-instance-agents.md). The stored node settings are applied
// by odin/instancepatch or refused by name, the operator's explicit grant is
// parsed by the ordinary `workflow run` grammar, and the run goes through the
// trusted launch path of odin/runhost. This file adds no grant and no driver.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "../../agentaccess"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import patch "../../instancepatch"
import x "../../instanceexecution"
import host "../../instancehost"
import lg "../../launchgate"
import ms "../../modelswitch"
import rh "../../runhost"

INSTANCE_SETTINGS_ARENA :: host.SETTINGS_ARENA

// Tokens of a launch grant: the run grammar takes 32 with its four fixed ones
// and the file.
INSTANCE_GRANT_TOKENS :: 27

instance_apply_settings :: proc(
	source: []u8, document: string, has_environment: bool, allocator: mem.Allocator,
) -> (host.Applied, string) {
	return host.apply_settings(source, document, has_environment, allocator)
}

// Pure argv decoding of everything after [--wait]. The strings of the result
// borrow argv. The placeholders for the store, run and file are never opened.
instance_launch_parse :: proc(rest: []string) -> (req: rh.Request, ok: bool) {
	if len(rest) == 0 || len(rest) > INSTANCE_GRANT_TOKENS { return }
	for token in rest {
		switch token {
		case "--help", "--store", "--run-id", "--allow-model", "--wait": return
		}
	}
	argv: [INSTANCE_GRANT_TOKENS + 5]string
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
instance_launch_fit :: proc(applied: []u8, document: string, launch: ^rh.Request, has_launch: bool, arena: mem.Allocator) -> (refusal: string) {
	if !has_launch { return "LaunchNotAuthorized" }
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
		_, route, _, ok := instance_profile_route(profile.id)
		if !ok { return "LaunchRefused: denied" }
		if why := instance_access_refusal(&plan, route); why != "" { return why }
	}
	return ""
}

@(private = "file")
instance_write_source :: proc(fd: posix.FD, source: []u8) -> bool {
	sent := 0
	for sent < len(source) {
		n := posix.write(fd, raw_data(source[sent:]), c.size_t(len(source[sent:])))
		if n < 0 && posix.errno() == .EINTR { continue }
		if n <= 0 { return false }
		sent += int(n)
	}
	return true
}

// Run one reserved agent session. why explains a run that never started.
instance_launch_execute :: proc(
	store_root, run_root: string, session: u64, source: []u8, selected: x.Digests, launch: rh.Request,
) -> (end: rh.Pinned_End, why: string) {
	// lifetime: path, cpath and croot outlive the engine run, which borrows path.
	path := fmt.aprintf("%s/run-%d.json", store_root, session)
	defer delete(path)
	cpath, cpath_err := strings.clone_to_cstring(path)
	if cpath_err != nil { return .Unstarted, "Resource" }
	defer delete(cpath)
	croot, croot_err := strings.clone_to_cstring(run_root)
	if croot_err != nil { return .Unstarted, "Resource" }
	defer delete(croot)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 { return .Unstarted, "IO" }
	defer posix.unlink(cpath)
	written := instance_write_source(fd, source)
	closed := posix.close(fd) == .OK
	if !written || !closed { return .Unstarted, "IO" }

	request := launch
	request.root, request.run_id, request.file = run_root, session, path
	intent, code := rh.launch_prepare(request, context.allocator)
	if code != "" { return .Unstarted, fmt.tprintf("LaunchRefused: %s", code) }
	if intent.legacy || intent.agents <= 0 || intent.plan_revision != selected.revision || intent.plan_instance != selected.instance {
		return .Unstarted, "Corrupt"
	}
	gate: lg.Gate
	lg.lg_init(&gate)
	if !lg.lg_prepare(&gate, true) || !lg.lg_publish(&gate, true) || !lg.lg_begin(&gate) ||
	   !lg.lg_identify(&gate, true) || !lg.lg_admit(&gate, true) {
		return .Unstarted, "Corrupt"
	}
	report := rh.launch_execute(&intent, &gate, nil, nil, context.allocator)
	// A refusal before the create leaves the gate published, where settle and
	// release answer false.
	_ = lg.lg_finish(&gate)
	_ = lg.lg_settle(&gate)
	_ = lg.lg_release(&gate)
	// The answer is the saved state, never the report.
	end = rh.pinned_observe(run_root, session, selected.revision, selected.instance)
	if end == .Unstarted {
		text := string(report.code[:report.code_len])
		why = fmt.tprintf("LaunchRefused: %s", text if text != "" else "internal")
		// Succeeds only on an empty folder.
		_ = posix.rmdir(croot)
	}
	return
}
