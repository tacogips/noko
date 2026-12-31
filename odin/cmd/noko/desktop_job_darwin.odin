#+build darwin
package main

import "core:sys/posix"
import app "../../appmodel"
import ar "../../approot"
import cat "../../catalog"
import desk "../../desktopjobs"
import dl "../../desktoplaunch"
import lg "../../launchgate"
import ph "../../planhost"
import rh "../../runhost"
import runhome "../../runhome"
import wh "../../workerhost"

desktop_job_main :: proc(args: []string) -> int {
	if len(args) < 2 {return 2}
	catalog_run := args[0] == "workflow" && args[1] == "run"
	instance_run := args[0] == "instance" && (args[1] == "run" || args[1] == "reload")
	if !catalog_run && !instance_run {return 2}
	req: rh.Request
	cmd: Instance_Command
	if catalog_run {
		kind: rh.Parse_Kind
		req, kind = rh.parse_request("run", args[2:])
		if kind != .Ok || !rh.catalog_launch_request_valid(req) {return 2}
	} else {
		ok: bool
		help: string
		cmd, help, ok = instance_parse(args[1:])
		if !ok || help != "" || (cmd.execution.verb != .Run && cmd.execution.verb != .Reload) {return 2}
	}
	child: desk.Child
	if !desk.child_open(args, &child) {return 2}
	code := 1
	if catalog_run && child.record.binding.mode == u8(app.Desktop_Mode.Catalog_Run) {
		code = desktop_catalog_run(&child, req)
	} else if instance_run && desktop_instance_bound(&child, &cmd) {
		code = desktop_instance_entry(&child, cmd, args)
	} else {
		_ = desk.child_notice(&child, .Refused)
	}
	if !desk.child_close(&child) {return 1}
	return code
}

@(private)
desktop_instance_bound :: proc(child: ^desk.Child, cmd: ^Instance_Command) -> bool {
	b := &child.record.binding
	mode := app.Desktop_Mode(b.mode)
	if mode == .Instance_Reload {
		if cmd.execution.verb != .Reload {return false}
	} else if mode == .Instance_Run || mode == .Instance_Concurrent {
		if cmd.execution.verb != .Run {return false}
	} else {return false}
	store: [4096]u8
	expected := desk.instance_root(child.home, store[:])
	if expected == "" || cmd.target.root != expected ||
	   cmd.target.profile != desk.wire_text(b.profile[:]) || u8(cmd.target.scope) != b.scope ||
	   cmd.execution.identity != desk.wire_text(b.id[:]) || cmd.execution.expected != b.revision {return false}
	fd := wh.open_root(expected)
	if fd < 0 {return false}
	pin, ok := wh.desktop_dir_pin(fd)
	closed := posix.close(posix.FD(fd)) == .OK
	return ok && closed && pin == b.store
}

@(private)
Desktop_Catalog_Call :: struct {
	child: ^desk.Child,
	state: Catalog_Run_State,
	req: rh.Request,
	selection: rh.Catalog_Selected,
	intent: rh.Catalog_Launch_Intent,
	admitted_notice, create_allowed: bool,
}

@(private)
desktop_opened_catalog :: proc(child: ^desk.Child) -> (cat.Verified_Root, bool) {
	// The inherited directories must be the default catalog roots for this
	// invocation and must match both descriptor pins in the authority frame.
	b := &child.record.binding
	for fd in i32(5)..=6 {
		if posix.fcntl(posix.FD(fd), .SETFD, i32(1)) != 0 {return {}, false}
		pinned, ok := wh.desktop_dir_pin(fd)
		expected := b.config if fd == 5 else b.catalog_store
		if !ok || pinned != expected {return {}, false}
		default_fd, status := ar.open(child.home, .Catalog_Config if fd == 5 else .Catalog_Store, false)
		if status != .Ready {return {}, false}
		got, verified := wh.desktop_dir_pin(default_fd)
		closed := posix.close(posix.FD(default_fd)) == .OK
		if !closed || !verified || got != expected {return {}, false}
	}
	return catalog_read_root()
}

@(private)
desktop_catalog_live :: proc(user: rawptr) -> bool {
	call := (^Desktop_Catalog_Call)(user)
	return desk.child_live(call.child) if call.admitted_notice else desk.child_admission_live(call.child)
}

@(private)
desktop_catalog_start :: proc(user: rawptr, out: ^rh.Catalog_Selected) -> rh.Catalog_Status {
	call := (^Desktop_Catalog_Call)(user)
	if !desktop_catalog_live(call) {return .Conflict}
	out^ = call.selection
	return .Ok
}

@(private)
desktop_catalog_facts :: proc(user: rawptr) -> lg.Catalog_Facts {
	call := (^Desktop_Catalog_Call)(user)
	if !desktop_catalog_live(call) {return {}}
	status := catalog_run_validate_held(&call.state, context.allocator)
	b := &call.child.record.binding
	grant, granted := dl.catalog_grant(call.child.home, desk.child_stamp(call.child), call.req, context.temp_allocator)
	facts := lg.Catalog_Facts{
		read = call.state.caller.read, source = call.state.caller.source, launch = granted,
		owner_pair = call.state.root.device == b.catalog_store.device && call.state.root.inode == b.catalog_store.inode &&
			call.state.root.config_device == b.config.device && call.state.root.config_inode == b.config.inode,
		current_key = status == .Ok, active = status == .Ok,
		revision = call.selection.revision == b.plan_revision, instance = call.selection.instance == b.plan_instance,
		request = granted && grant.digest == call.child.record.grant && desktop_catalog_live(call),
	}
	return facts
}

@(private)
desktop_catalog_revalidate :: proc(user: rawptr) -> rh.Catalog_Status {
	f := desktop_catalog_facts(user)
	if !f.read || !f.source || !f.launch {return .Unauthorized}
	if !f.owner_pair || !f.current_key || !f.active || !f.revision || !f.instance || !f.request {return .Conflict}
	return .Ok
}

@(private)
desktop_catalog_release :: proc(user: rawptr) -> bool {
	call := (^Desktop_Catalog_Call)(user)
	call.selection = {}
	return catalog_run_release(&call.state)
}

@(private)
desktop_catalog_journal :: proc(user: rawptr) {
	call := (^Desktop_Catalog_Call)(user)
	call.admitted_notice = desk.child_notice(call.child, .Admitted)
}

@(private)
desktop_catalog_run :: proc(child: ^desk.Child, req: rh.Request) -> int {
	b := &child.record.binding
	path_buf: [4096]u8
	path, found := runhome.root(child.home, b.number, path_buf[:])
	if !found || req.root != path || req.run_id != b.number || req.snapshot.authority != b.authority ||
	   req.snapshot.id != desk.wire_text(b.id[:]) || req.snapshot.sequence != i64(b.revision) {return 2}
	call := Desktop_Catalog_Call{child = child, req = req}
	root, valid := desktop_opened_catalog(child)
	if !valid {
		_ = desk.child_notice(child, .Refused)
		return 1
	}
	call.state.root = root
	report := desktop_catalog_execute(&call)
	released := true
	if call.state.opened {released = desktop_catalog_release(&call) && released}
	if call.state.retained {released = catalog_run_close_owner(&call.state) && released}
	if !call.state.retained {released = catalog_close_root_checked(root) && released}
	if !released || call.state.retained || call.state.cleanup_failed {return 1}
	if !report.committed && !call.create_allowed {_ = desk.child_notice(child, .Refused)}
	if !report.ok || !report.terminal {return 1}
	if call.admitted_notice {_ = desk.child_notice(child, .Finished)}
	return report.exit_code
}

@(private)
desktop_catalog_execute :: proc(call: ^Desktop_Catalog_Call) -> rh.Launch_Report {
	child := call.child
	b := &child.record.binding
	req, root := call.req, call.state.root
	if !rh.catalog_launch_prepare(&call.intent, req) || call.intent.device != b.store.device ||
	   call.intent.inode != b.store.inode || !catalog_run_roots_apart(root, req.root) {return {}}
	call.state.expected = {req.snapshot.authority, req.snapshot.id, req.snapshot.sequence}
	call.state.inputs = ph.input_view(&call.req.inputs)
	caller := cat.Caller{principal = rh.NATIVE_CATALOG_OWNER, read = true, source = true}
	pair := cat.Digest_Pair{b.plan_revision, b.plan_instance}
	if catalog_run_begin_as(&call.state, &call.selection, caller, pair, desktop_catalog_live, call, context.allocator) != .Ok {
		return {}
	}
	review: rh.Catalog_Launch_Review
	if !rh.catalog_launch_admit(&call.intent, call.selection, context.allocator, &review) ||
	   rh.desktop_catalog_preview(req, &review) != child.record.preview ||
	   desktop_catalog_revalidate(call) != .Ok {return {}}
	gate: lg.Gate
	lg.lg_init(&gate)
	if !lg.lg_prepare(&gate, true) || !lg.lg_publish(&gate, true) || !lg.lg_begin(&gate) ||
	   !lg.lg_identify(&gate, true) || !lg.lg_admit(&gate, true) {return {}}
	host := rh.Catalog_Host{ctx = call, begin = desktop_catalog_start, revalidate = desktop_catalog_revalidate, release = desktop_catalog_release}
	return rh.catalog_launch_execute(&call.intent, &host, &gate, desktop_catalog_live, call,
		desktop_catalog_before_create, call, context.allocator, desktop_catalog_journal, call)
}

@(private)
desktop_catalog_before_create :: proc(user: rawptr) -> lg.Catalog_Facts {
	call := (^Desktop_Catalog_Call)(user)
	facts := desktop_catalog_facts(call)
	call.create_allowed = true
	return facts
}
