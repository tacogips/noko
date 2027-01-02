#+build darwin
package runhost

import "core:mem"
import "core:sys/posix"
import cr "../commandrun"
import fc "../flowcore"
import fp "../flowplan"
import fr "../flowrun"
import pxl "../pluginexec/local"
import sg "../stepgrant"
import st "../runstore"
import wc "../workflowcall"

@(private)
Mixed_Launch_File :: struct {
	device, inode, links, size: u64,
	uid, mode: u32,
}

@(private)
Mixed_Launch_Command :: struct {
	root, cwd: cr.Directory_Identity,
	file:      Mixed_Launch_File,
	digest:    [32]u8,
}

@(private)
Mixed_Launch_Plugin :: struct {
	digest:  [32]u8,
	trust:   pxl.Step_Trust,
	program: Mixed_Launch_File,
}

// Value-only commitments. The existing admission and binding own the plan,
// exact frozen callee bytes, and target seal used by the scheduler.
@(private)
Mixed_Launch_Commitment :: struct {
	callee:        [wc.MAX_ID]u8,
	callee_len:    int,
	callee_file:   Mixed_Launch_File,
	callee_digest: [32]u8,
	tree:          [32]u8,
	seal:          [32]u8,
	plugin:        Mixed_Launch_Plugin,
	command:       Mixed_Launch_Command,
}

@(private)
launch_mixed_file :: proc(path: string) -> (Mixed_Launch_File, bool) {
	d, i, links, size, uid, mode, ok := launch_file_meta(path)
	return {d, i, links, size, uid, mode}, ok && mode & 0o170000 == 0o100000
}

@(private)
launch_mixed_dir :: proc(path: string) -> (cr.Directory_Identity, bool) {
	if !dir_owned_ok(path, false) {return {}, false}
	d, i, _, _, uid, mode, ok := launch_file_meta(path)
	return {d, i}, ok && uid == u32(posix.geteuid()) && mode & 0o170000 == 0o040000
}

@(private)
launch_mixed_command :: proc(s: ^Session) -> (Mixed_Launch_Command, bool) {
	source, mixed := mixed_source_of(s.plan)
	if !mixed {return {}, false}
	route, routed := fc.mixed_target(s.plan, source, 0)
	if !routed || route.kind != .Command {return {}, false}
	step, found := fp.step(&s.admitted.handle, fp.Step_Index(route.step))
	view, command := fp.command(&s.admitted.handle, step.node)
	executable, present := fp.command_arg(&s.admitted.handle, step.node, 0)
	if !found || !command || !present {return {}, false}
	buf: [2200]u8
	cwd, fits := command_cwd(s.req.command_dir, view.cwd, buf[:])
	if !fits {return {}, false}
	fd, device, inode, reason := walk_root(s.req.command_dir)
	if reason != .None || !release_slot({}, &fd) {return {}, false}
	root := cr.Directory_Identity{device, inode}
	dir, dir_ok := launch_mixed_dir(cwd)
	if !dir_ok || root.device != dir.device {return {}, false}
	file, digest, ready := launch_mixed_executable(executable)
	return {root, dir, file, digest}, ready
}

@(private)
launch_mixed_executable :: proc(path: string) -> (Mixed_Launch_File, [32]u8, bool) {
	file, ok := launch_mixed_file(path)
	if !ok {return {}, {}, false}
	digest, hashed := hash_executable(path, file.device, file.inode)
	after, still := launch_mixed_file(path)
	return file, digest, hashed && still && after == file
}

@(private)
launch_mixed_plugin_identity :: proc(target: ^pxl.Step_Target) -> (Mixed_Launch_Plugin, bool) {
	file, ok := launch_mixed_file(target.program)
	return {target.digest, target.trust, file}, ok
}

@(private)
launch_mixed_target :: proc(probe: ^Session) -> (Mixed_Launch_Plugin, bool) {
	if probe.plan.plugins != 1 {return {}, false}
	for target in probe.plugin.targets {
		if target != nil {return launch_mixed_plugin_identity(target)}
	}
	return {}, false
}

@(private)
launch_mixed_request :: proc(req: Request) -> bool {
	req := req
	return validate_request(req) && req.op == .Run && req.workflows && req.commands &&
		req.plugins && req.command_dir == req.plugin_dir && !req.has_snapshot &&
		request_given(&req, false) == (sg.Needs{.Command, .Plugin}) &&
		req.media_grant == "" && req.native == {} &&
		req.max_steps == fr.MAX_BUDGET && req.deadline_ms == fr.DEFAULT_DEADLINE_MS
}

@(private)
launch_mixed_leaf :: proc(s: ^Session) -> (^wc.Callee, bool) {
	tree := s.calls.tree
	if tree == nil || tree.callees.n != 1 || tree.callees.needs != sg.bits({.Command, .Plugin}) ||
	   tree.callees.rows[0].needs != sg.bits({.Plugin}) {return nil, false}
	return &tree.callees.rows[0], true
}

// Read-only owner preview. This uses ordinary file admission and the same
// checked calls_open and seal_step_tree as execute_run, before any bind.
launch_mixed_prepare :: proc(req: Request, a: mem.Allocator) -> (Launch_Intent, string) {
	if !launch_mixed_request(req) {return {}, "usage"}
	if !launch_file_private(req.file) {return {}, "denied"}
	fd, device, inode, reason := walk_root(req.root)
	if reason != .None {return {}, "io"}
	absent := launch_ids_absent(fd, req.run_id)
	if !release_slot({}, &fd) {return {}, "io"}
	if !absent {return {}, "stale"}
	file, ok := launch_mixed_file(req.file)
	if !ok {return {}, "io"}
	snap := effective_source_snapshot(req.file, file.device, file.inode, file.size, true, a)
	defer launch_snapshot_free(snap, a)
	if snap.status != .Ok {
		switch snap.status {
		case .Limit: return {}, "limit"
		case .Out_Of_Memory: return {}, "out_of_memory"
		case .Io, .Ok: return {}, "io"
		}
	}
	s, err := new(Session, a)
	if err != nil {return {}, "out_of_memory"}
	s.a, s.req = a, req
	s.root_fd, s.host_fd, s.lock_fd, s.result_ctx.host_fd = -1, -1, -1, -1
	defer _ = cleanup_session(s)
	// Preview uses the same target capture as execution. Its platform only
	// supplies snapshots. No callback retains the launch frame.
	preview: Launch_Run
	s.mixed_launch = &preview
	s.platform.snapshot = native_snapshot
	ad, qplan, code := admit_or_question(snap.bytes, false, a, command = req.commands, workflow = req.workflows)
	if code != "" {return {}, code}
	s.admitted, s.qplan = ad, qplan
	if qplan != nil {return {}, "denied"}
	s.plan = admitted_plan(&s.admitted)
	s.rule = ACCESS_CREATE_RULE
	apply_access_rule(s.plan, s.rule)
	if _, mixed := mixed_source_of(s.plan); !mixed {return {}, "denied"}
	out: Report
	_, given, granted := admit_step_tree(s, &out, false)
	if !granted {return {}, "denied"}
	row, leaf := launch_mixed_leaf(s)
	if !leaf {return {}, "denied"}
	if refuse_access(s, &out, s.plan) {return {}, "denied"}
	seal, sealed := seal_step_tree(s, &out, given)
	if !sealed {return {}, "denied"}
	plugin, pinned := s.calls.tree.mixed_launch_plugin.?
	command, ready := launch_mixed_command(s)
	if !pinned || !ready || len(s.targets) != 1 {return {}, "denied"}
	frozen := Mixed_Launch_Commitment{
		callee_digest = row.digest, tree = s.calls.tree.digest, seal = seal, plugin = plugin, command = command,
	}
	frozen.callee_len = copy(frozen.callee[:], row.id)
	path: [1280]u8
	callee := call_source_path(req.workflow_dir, row.id, &path)
	callee_file, exists := launch_mixed_file(callee)
	if !exists {return {}, "io"}
	frozen.callee_file = callee_file
	intent := Launch_Intent{
		req = req, device = device, inode = inode, file_device = file.device, file_inode = file.inode, file_size = file.size,
		digest = sha256(snap.bytes), plan_revision = s.admitted.revision, plan_instance = s.admitted.instance,
		max_issues = s.admitted.max_issues, effective = launch_issue_limit(req.max_steps, s.admitted.max_issues, false, false),
		mixed = frozen, private_source = true,
	}
	probe := Launch_Run{intent = &intent, a = a}
	if !launch_mixed_callee_unchanged(&intent, a) || !launch_file_unchanged(&probe) {return {}, "denied"}
	return intent, ""
}

@(private)
launch_mixed_snapshot :: proc(intent: ^Launch_Intent, path: string, a: mem.Allocator) -> fr.Snapshot {
	frozen, ok := intent.mixed.?
	if !ok {return {status = .Io}}
	if path == intent.req.file {
		snap := effective_source_snapshot(path, intent.file_device, intent.file_inode, intent.file_size, true, a)
		if snap.status != .Ok || sha256(snap.bytes) == intent.digest {return snap}
		launch_snapshot_free(snap, a)
		return {status = .Io}
	}
	buf: [1280]u8
	if path != call_source_path(intent.req.workflow_dir, string(frozen.callee[:frozen.callee_len]), &buf) {
		return {status = .Io}
	}
	file, before := launch_mixed_file(path)
	if !before || file != frozen.callee_file {return {status = .Io}}
	snap := effective_source_snapshot(path, file.device, file.inode, file.size, false, a, no_follow = true)
	if snap.status != .Ok {return snap}
	after, still := launch_mixed_file(path)
	if !still || after != file || sha256(snap.bytes) != frozen.callee_digest {
		launch_snapshot_free(snap, a)
		return {status = .Io}
	}
	return snap
}

@(private)
launch_mixed_callee_unchanged :: proc(intent: ^Launch_Intent, a: mem.Allocator) -> bool {
	frozen, ok := intent.mixed.?
	if !ok {return false}
	buf: [1280]u8
	path := call_source_path(intent.req.workflow_dir, string(frozen.callee[:frozen.callee_len]), &buf)
	// A root definition cannot also be the admitted plugin leaf.
	if path == intent.req.file {return false}
	snap := launch_mixed_snapshot(intent, path, a)
	defer launch_snapshot_free(snap, a)
	return snap.status == .Ok
}

// The real admitted tree and binding are present here, under the store owner,
// immediately before create. Resolve the leaf again to compare live authority
// with both the preview and the target actually selected by execute_run.
@(private)
launch_mixed_revalidate :: proc(l: ^Launch_Run, s: ^Session) -> bool {
	intent := l.intent
	frozen, ok := intent.mixed.?
	if !ok || !launch_mixed_request(s.req) || s.device != intent.device || s.inode != intent.inode ||
	   s.admitted.revision != intent.plan_revision || s.admitted.instance != intent.plan_instance ||
	   s.admitted.max_issues != intent.max_issues || s.header.limit != intent.effective ||
	   s.header.deadline_ms != intent.req.deadline_ms || s.identity.run_id != intent.req.run_id ||
	   s.identity.definition != intent.digest || !s.header.commands || !s.header.dynamic_items ||
	   s.authority != (sg.Needs{.Command, .Plugin}) || !s.calls.granted ||
	   !launch_identity_free(l) {return false}
	row, leaf := launch_mixed_leaf(s)
	if !leaf {return false}
	binding, decoded := decode_binding_info(s.binding_bytes[:])
	if !decoded || binding.kind != .Ordinary || binding.version != .Plan_1 ||
	   binding.header != s.header || binding.fingerprint != frozen.tree ||
	   !s.has_pin || s.pin != intent.plan_instance || !binding_policy_ok(binding, s.pin) {return false}
	tree := s.calls.tree
	target, pinned := tree.mixed_launch_plugin.?
	if !pinned || target != frozen.plugin || row.id != string(frozen.callee[:frozen.callee_len]) ||
	   row.digest != frozen.callee_digest || tree.digest != frozen.tree || sha256(tree.file) != frozen.tree ||
	   tree.callees.grant != frozen.seal || s.binding_fp != frozen.tree ||
	   tree.callees.max_steps != intent.req.max_steps {return false}
	out: Report
	ad, admitted := call_admit_row(s, &out, row)
	if !admitted {return false}
	probe, made := call_probe_open(s, ad)
	if !made {return false}
	defer call_probe_release(probe)
	if !plugin_resolve(probe, &out) {return false}
	fresh, found := launch_mixed_target(probe)
	if !found || fresh != frozen.plugin {return false}
	cmd, ready := launch_mixed_command(s)
	if !ready || cmd != frozen.command || !launch_mixed_callee_unchanged(intent, l.a) ||
	   !launch_file_unchanged(l) {return false}
	fd, device, inode, reason := walk_root(intent.req.root)
	if reason != .None {return false}
	return release_slot({}, &fd) && device == s.device && inode == s.inode &&
	       st.owner_bound(&s.owner, s.token) == .None && launch_ids_absent(s.root_fd, s.req.run_id)
}

// The service replies only for the committed plan and tree. The ordinary
// launch_confirm also checks the saved receipt and journal chain against the
// execution report.
@(private)
launch_mixed_confirm :: proc(intent: ^Launch_Intent, view: ^View, receipt: ^Receipt_Data) -> bool {
	frozen, pinned := intent.mixed.?
	if !pinned {return false}
	fd, device, inode, reason := walk_root(intent.req.root)
	if reason != .None || !release_slot({}, &fd) || device != intent.device || inode != intent.inode {return false}
	info, ok := decode_binding_info(receipt.binding[:])
	return ok && info.kind == .Ordinary && info.version == .Plan_1 &&
	       info.header.commands && info.header.dynamic_items && info.fingerprint == frozen.tree &&
	       info.header.limit == intent.effective && info.header.deadline_ms == intent.req.deadline_ms &&
	       info.header.identity.definition == intent.digest &&
	       view.plan_instance == intent.plan_instance && view.plan_revision == intent.plan_revision
}
