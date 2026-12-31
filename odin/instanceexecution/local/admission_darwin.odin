#+build darwin
package instance_local

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"

import aa "../../agentaccess"
import app "../../appmodel"
import fp "../../flowplan"
import bridge "../../flowplan/local"
import ph "../../planhost"
import sg "../../stepgrant"
import fr "../../flowrun"
import x ".."
import host "../../instancehost"
import ins "../../instances"
import ms "../../modelswitch"
import rh "../../runhost"

MAX_ACCESS :: fr.MAX_NODES

Access_Row :: struct {
	id: app.Desktop_Text,
	access: aa.Access,
}

Review :: struct {
	choice: app.Desktop_Choice,
	selected: x.Digests,
	access: [MAX_ACCESS]Access_Row,
	count: int,
	steps: u32,
	deadline_ms: u64,
	grant_paths: [1 + 2 * ms.MAX_PROFILES]ins.Path_Stamp,
	legacy_effort_medium: bool,
	models: [ms.MAX_PROFILES]Names,
	workdir, definition: Path_Text,
	executables, homes: [ms.MAX_PROFILES]Path_Text,
	profiles: int,
	default_profile: ms.Profile_ID,
	profile_mode: bool,
}

Path_Text :: struct {bytes: [1023]u8, length: int}

@(private)
save_path :: proc(out: ^Path_Text, text: string) {
	out.length = copy(out.bytes[:], text)
}

path_text :: proc(text: ^Path_Text) -> string {
	return string(text.bytes[:text.length])
}

Target :: struct {
	root: string,
	binding: app.Desktop_Instance,
	home: string, // private config HOME, borrowed for the operation
}

target_of :: proc(t: ^Target) -> ins.Target {
	return {t.root, app.desktop_string(&t.binding.profile), ins.Scope(t.binding.scope)}
}

locked_binding :: proc(b: app.Desktop_Instance) -> host.Desktop_Binding {
	return {
		root = {b.root.device, b.root.inode}, birth = {b.birth.revision, b.birth.instance}, row = b.revision,
		selection = {b.selected, b.selection_revision, {b.digests.revision, b.digests.instance}},
	}
}

@(private)
hash_text :: proc(h: ^sha2.Context_256, text: string) {
	sha2.update(h, transmute([]u8)text)
	end := [1]u8{0}
	sha2.update(h, end[:])
}

// Length of each token is bounded by the CLI. NUL is reserved as the
// delimiter so differences in operand boundaries affect the commitment.
argv_digest :: proc(args: []string) -> (out: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	for arg in args {
		for byte in transmute([]u8)arg {if byte == 0 {return {}}}
		hash_text(&h, arg)
	}
	sha2.final(&h, out[:])
	return
}

@(private)
hash_pin :: proc(h: ^sha2.Context_256, pin: ^ins.Path_Stamp) {
	text: [256]u8
	hash_text(h, fmt.bprintf(text[:], "%d %d %d %d %d %d %d %d %d %d",
		pin.root.device, pin.root.inode, pin.uid, pin.mode, pin.links, pin.size,
		pin.modified.tv_sec, pin.modified.tv_nsec, pin.changed.tv_sec, pin.changed.tv_nsec))
	sha2.update(h, pin.digest[:])
}

@(private)
review_digest :: proc(source: []u8, selected: ^x.Digests, file: ^ins.Path_Stamp, grant: ^[32]u8) -> (out: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	hash_text(&h, "noko-instance-preview-v1")
	sha2.update(&h, selected.revision[:])
	sha2.update(&h, selected.instance[:])
	sha2.update(&h, grant[:])
	hash_pin(&h, file)
	sha2.update(&h, source)
	sha2.final(&h, out[:])
	return
}

@(private)
read_grant_path :: proc(out: ^ins.Path_Stamp, path: string, kind: ins.Local_Path) -> bool {
	_, pin, why := ins.capture_path(path, kind)
	if why != .None {return false}
	out^ = pin
	return true
}

// Captures every grant path, including routes outside the initial selection.
// No executable is invoked. String fields still borrow the reviewed argv.
grant_review :: proc(req: rh.Request, out: ^Review) -> (digest: [32]u8, ok: bool) {
	out.grant_paths = {}
	out.profiles = 0
	out.profile_mode = req.profile_mode
	wd := req.workdir if req.profile_mode else req.grant.working_dir
	if req.has_grant || req.profile_mode {
		if !read_grant_path(&out.grant_paths[0], wd, .Workspace) {return {}, false}
		save_path(&out.workdir, wd)
	}
	if req.profile_mode {
		profiles: [ms.MAX_PROFILES]rh.Profile_Grant
		grants: [ms.MAX_PROFILES]fr.Grant
		if !rh.profile_preflight(req, &profiles, &grants) {return {}, false}
		out.profiles, out.default_profile = req.profile_count, req.catalog.default
		for i in 0 ..< req.profile_count {
			// Check preflight's canonical member against the original argv
			// order used in model consent and the review rows.
			arg := req.profiles[i]
			member := &profiles[0]
			for j in 0 ..< req.profile_count {
				if profiles[j].id == arg.id {member = &profiles[j]; break}
			}
			if member.id != arg.id {return {}, false}
			save_path(&out.executables[i], member.executable)
			save_path(&out.homes[i], member.private_root)
			exe, home := &out.grant_paths[1 + 2*i], &out.grant_paths[2 + 2*i]
			if !read_grant_path(exe, member.executable, .Executable) || exe.digest != member.exe_digest ||
			   !read_grant_path(home, member.private_root, .Private_Home) {return {}, false}
		}
	} else if req.has_grant {
		out.profiles, out.default_profile = 1, .Claude
		save_path(&out.executables[0], req.grant.executable)
		save_path(&out.homes[0], req.grant.home)
		if !read_grant_path(&out.grant_paths[1], req.grant.executable, .Executable) ||
		   !read_grant_path(&out.grant_paths[2], req.grant.home, .Private_Home) {return {}, false}
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	hash_text(&h, "noko-instance-grant-v1")
	if req.profile_mode {
		for i in 0 ..< req.profile_count {
			hash_text(&h, req.profiles[i].model)
		}
	} else if req.has_grant {
		hash_text(&h, req.grant.model)
		hash_text(&h, "medium" if req.grant.effort_medium else "")
	}
	for &pin in out.grant_paths {hash_pin(&h, &pin)}
	sha2.final(&h, digest[:])
	return digest, true
}

@(private)
access_review :: proc(source: []u8, out: ^Review) -> string {
	plan, summary, why := host.compile_settings_plan(source, context.allocator)
	defer fp.release(&plan)
	if why != "" {return why}
	out.steps = summary.max_issues
	for i in 0 ..< summary.nodes {
		node, present := fp.node(&plan, fp.Node_Index(i))
		if !present {return "Corrupt"}
		if node.access.source == .None {continue}
		id, ok := app.desktop_text(node.id)
		if !ok || out.count >= len(out.access) || aa.name(node.access.level) == "" ||
		   aa.source_name(node.access.source) == "" {return "Corrupt"}
		out.access[out.count] = {id, node.access}
		out.count += 1
	}
	return "" if out.count == int(summary.agents) else "Corrupt"
}

// Fully reapply under the transaction. A returned model may borrow arena;
// callers that retain the request must copy its resolved legacy model.
fit_review :: proc(target: ^Target, view: ^ins.Key_View, record: x.Record, req: ^rh.Request, granted: bool,
	out: ^Review, arena: mem.Allocator) -> string {
	applied, why := apply_settings(view.source, view.configuration, view.row.env.count > 0, context.allocator)
	defer wipe_source(applied.source)
	if why != "" {return why}
	if applied.authored != record.selected || applied.applied != record.selected ||
	   string(applied.source) != string(view.source) {return "Unselected"}
	if granted && applied.agents == 0 {return "LaunchNotNeeded"}
	if applied.agents > 0 {
		if !granted || (req.has_grant && req.grant.model == "") {return "LaunchNotAuthorized"}
		if problem := launch_fit(view.source, view.configuration, req, arena, every_profile = true); problem != "" {return problem}
		if problem := engine_fit(view.source, record.selected, req); problem != "" {return problem}
	}
	grant, ok := grant_commitment(target.home, &target.binding, req, out)
	if !ok {return "LaunchRefused: grant paths"}
	out.choice.grant = grant
	out.legacy_effort_medium = req.grant.effort_medium
	out.selected = record.selected
	out.choice.preview = review_digest(view.source, &out.selected, &{}, &grant)
	if problem := access_review(view.source, out); problem != "" {return problem}
	limits := rh.Request{max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS} if !granted else req^
	out.steps = min(out.steps, limits.max_steps)
	out.deadline_ms = limits.deadline_ms
	return ""
}

// Materialize the same durable plan consumed by the engine, with the
// instance caller's empty input set and no filesystem or process effects.
@(private)
engine_fit :: proc(source: []u8, selected: x.Digests, req: ^rh.Request) -> string {
	caps := ph.runtime_caps(true, {})
	plan, diagnostic := ph.open_inputs(source, {}, caps, context.allocator)
	defer fp.release(&plan)
	if diagnostic.code != .None {return "DefinitionDenied"}
	sum, ok := fp.summary(&plan)
	if !ok || sum.revision != selected.revision || sum.instance != selected.instance {return "Corrupt"}
	owner, reason := bridge.open_owner(&plan, caps, context.allocator)
	if reason != .None {return "DefinitionDenied"}
	defer bridge.release_owner(&owner)
	durable := bridge.owner_plan(&owner)
	rh.apply_access_rule(durable, rh.ACCESS_CREATE_RULE)
	if fr.plan_versioned(durable) || sg.admit_run(rh.plan_needs(durable), rh.request_given(req, false)) != .Granted {
		return "DefinitionDenied"
	}
	if req.has_grant && fr.grant_access_check(durable, &req.grant).refused {return "AccessUnsupported"}
	if req.profile_mode {
		for profile in req.profiles[:req.profile_count] {
			_, route, _, mapped := instance_profile_route(profile.id)
			if !mapped || fr.grant_access_check(durable, &fr.Grant{route = route}).refused {return "AccessUnsupported"}
		}
	}
	return ""
}

@(private)
wipe_source :: proc(source: []u8) {
	if len(source) > 0 {mem.zero_explicit(raw_data(source), len(source))}
	delete(source)
}

@(private)
Review_Call :: struct {
	target: Target,
	out: ^Review,
	launch: rh.Request,
	granted: bool,
	path: string,
	mode: app.Desktop_Mode,
	failure: string,
	applied: []u8,
	frozen: ^app.Desktop_Choice, // lifetime: borrowed through the child call
	user: rawptr,
	alive: proc(user: rawptr) -> bool,
}

@(private)
visit_review :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Review_Call)(ctx)
	out := call.out
	if !host.desktop_matches(locked_binding(call.target.binding), p) {
		call.failure = "Stale"
		return {}
	}
	c, _ := host.decision_context(p, 0)
	cohort := host.active_cohort(p)
	if cohort.inconsistent || cohort.count > x.MAX_CONCURRENT {
		call.failure = "Corrupt"
		return {}
	}
	out.choice.active_sessions, out.choice.active_count = cohort.sessions, u8(cohort.count)
	if call.mode == .Instance_Reload {return visit_reload(call, p, c, cohort)}
	out.choice.next_session = p.next
	request := x.Request{op = .Run, expected = call.target.binding.revision}
	d := x.decide_overlap(c, request, .Concurrent_Run, cohort) if call.mode == .Instance_Concurrent else x.decide(c, request)
	call.failure = host.REASONS[d.reason]
	if d.reason != .None {return {}}
	workspace, err := make([]u8, SETTINGS_ARENA)
	if err != nil {
		call.failure = "Resource"
		return {}
	}
	defer wipe_source(workspace)
	arena: mem.Arena
	mem.arena_init(&arena, workspace)
	call.failure = fit_review(&call.target, p, d.record, &call.launch, call.granted, out, mem.arena_allocator(&arena))
	return {}
}

@(private)
visit_reload :: proc(call: ^Review_Call, view: ^ins.Key_View, c: x.Context, cohort: x.Cohort) -> ins.Change {
	out := call.out
	if cohort.starting {
		call.failure = "Busy"
		return {}
	}
	source, _, pin, why := ins.read_selection_pinned(call.path, ins.text_string(&view.row.binding.workflow))
	if why != .None {
		call.failure = ins.error_names[why]
		return {}
	}
	defer wipe_source(source)
	applied, refusal := apply_settings(source, view.configuration, view.row.env.count > 0, context.allocator)
	call.applied = applied.source
	if refusal != "" {
		call.failure = refusal
		return {}
	}
	request := x.Request{op = .Reload, expected = call.target.binding.revision, candidate = applied.authored, applied = applied.applied}
	decision := x.decide_overlap(c, request, .Future_Reload, cohort)
	call.failure = host.REASONS[decision.reason]
	if decision.reason != .None {return {}}
	out.selected = applied.applied
	save_path(&out.definition, call.path)
	call.failure = access_review(applied.source, out)
	if call.failure != "" {return {}}
	out.choice.preview = review_digest(applied.source, &out.selected, &pin, &{})
	if call.frozen == nil {return {}}
	if out.choice != call.frozen^ || call.alive == nil || !call.alive(call.user) {
		call.failure = "Stale"
		return {}
	}
	return {effect = decision.effect, selection = decision.selection, source = applied.source}
}

// Construct the exact public argv tail. The returned view borrows slots, root,
// the binding and optional operands through the synchronous launcher call.
command_tail :: proc(t: ^Target, mode: app.Desktop_Mode, operands: []string,
	slots: ^[40]string, digits: ^[24]u8) -> []string {
	revision := fmt.bprintf(digits[:], "%d", t.binding.revision)
	verb := "reload" if mode == .Instance_Reload else "run"
	scope := "user" if t.binding.scope == .User else "project"
	args := [?]string{"instance", verb, "--store", t.root, "--profile", app.desktop_string(&t.binding.profile),
		"--scope", scope, "--identity", app.desktop_string(&t.binding.identity), "--if-revision", revision}
	n := copy(slots[:], args[:])
	if mode == .Instance_Reload {
		if len(operands) != 1 || !ins.path_ok(operands[0]) {return nil}
		slots[n], slots[n+1] = "--definition", operands[0]
		return slots[:n+2]
	}
	if len(operands) > GRANT_TOKENS || (mode != .Instance_Run && mode != .Instance_Concurrent) {return nil}
	slots[n] = "--wait"
	n += 1
	n += copy(slots[n:], operands)
	return slots[:n]
}

@(private)
review_call :: proc(target: Target, mode: app.Desktop_Mode, operands, args: []string, out: ^Review) -> (Review_Call, bool) {
	out^ = {}
	if target.binding.root.inode == 0 || (target.binding.scope != .User && target.binding.scope != .Project) ||
	   target.binding.birth.revision == {} || target.binding.birth.instance == {} ||
	   target.binding.revision == 0 || len(args) == 0 {return {}, false}
	call := Review_Call{target = target, mode = mode, out = out}
	out.choice = {mode = mode, instance = target.binding, operation = argv_digest(args)}
	if out.choice.operation == {} {return {}, false}
	#partial switch mode {
	case .Instance_Reload:
		if len(operands) != 1 || !ins.path_ok(operands[0]) {return {}, false}
		call.path = operands[0]
	case .Instance_Run, .Instance_Concurrent:
		if len(operands) > 0 {
			request, ok := launch_parse(operands)
			if !ok {return {}, false}
			call.launch, call.granted = request, true
			call.launch.root = target.root
		}
	case:
		return {}, false
	}
	return call, true
}

preview :: proc(target: Target, mode: app.Desktop_Mode, operands, args: []string, out: ^Review) -> string {
	call, ok := review_call(target, mode, operands, args, out)
	if !ok {return "InvalidInput"}
	pin := locked_binding(target.binding).root
	why := ins.execution_transact(target_of(&call.target), app.desktop_string(&call.target.binding.identity), false, &pin, &call, visit_review)
	wipe_source(call.applied)
	return call.failure if why == .None else ins.error_names[why]
}

// Rebuild the same preview under the writer immediately before Select. The
// returned selection is usable only when the publication and readback agree.
reload_desktop :: proc(target: Target, args: []string, definition: string, frozen: ^app.Desktop_Choice,
	user: rawptr, alive: proc(user: rawptr) -> bool) -> string {
	if frozen == nil || alive == nil || !alive(user) {return "Denied"}
	review: Review
	call, ok := review_call(target, .Instance_Reload, {definition}, args, &review)
	if !ok {return "InvalidInput"}
	call.frozen, call.user, call.alive = frozen, user, alive
	pin := locked_binding(target.binding).root
	to := target_of(&call.target)
	id := app.desktop_string(&call.target.binding.identity)
	why := ins.execution_transact(to, id, true, &pin, &call, visit_review)
	wipe_source(call.applied)
	if why != .None {return ins.error_names[why]}
	if call.failure != "" {return call.failure}
	call.target.binding.selected = true
	call.target.binding.selection_revision = target.binding.revision
	call.target.binding.digests = {review.selected.revision, review.selected.instance}
	check := Review_Call{target = call.target}
	why = ins.execution_transact(to, id, false, &pin, &check, visit_reload_readback)
	if why != .None || check.failure != "" {return "Indeterminate"}
	return ""
}

@(private)
visit_reload_readback :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Review_Call)(ctx)
	if !host.desktop_matches(locked_binding(call.target.binding), p) {call.failure = "Stale"}
	return {}
}
