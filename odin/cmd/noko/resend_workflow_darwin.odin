package main

import "core:crypto/cert_store"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:time"
import exec "../../connectors/resend/execution"
import spec "../../connectors/resend/spec"
import fp "../../flowplan"
import "../../flowrun"
import rh "../../runhost"
import "../../operator"
import "../../pdfcli"

@(private)
resend_snapshot_command :: proc(args: []string) -> (int, bool) {
	for arg in args {
		if arg == "--snapshot" || arg == "--step" {
			direct: [24]string
			return resend_snapshot_parse(args, direct[:])
		}
	}
	return 0, false
}

@(private)
resend_snapshot_parse :: proc(args: []string, direct: []string) -> (int, bool) {
	n := 0
	snapshot, step: string
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--snapshot", "--step":
			if i + 1 == len(args) || args[i+1] == "" {return resend_snapshot_invalid(), true}
			if args[i] == "--snapshot" {
				if snapshot != "" {return resend_snapshot_invalid(), true}
				snapshot = args[i+1]
			} else {
				if step != "" {return resend_snapshot_invalid(), true}
				step = args[i+1]
			}
			i += 1
		case:
			if n == len(direct) {return resend_snapshot_invalid(), true}
			direct[n] = args[i]
			n += 1
		}
	}
	selection, valid := spec.parse(direct[:n])
	if !valid || selection.mode != .Plan || snapshot == "" || step == "" {return resend_snapshot_invalid(), true}
	return with_service_step(snapshot, step, &selection, resend_snapshot_preview), true
}

@(private)
resend_snapshot_invalid :: proc() -> int {
	return service_error("noko: resend: invalid snapshot preview arguments\n", 2)
}

@(private)
resend_snapshot_preview :: proc(ctx: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op,
                                value: fp.Native_View) -> int {
	view, typed := value.(fp.Resend_View)
	direct := (^spec.Selection)(ctx)
	if !typed || op != .Resend || direct.id != view.operation || direct.account != view.account ||
				direct.input != view.input || direct.target != view.target {
		return resend_exit(.Denied)
	}
	grant := rh.Resend_Grant{operation = direct.id, account = direct.account, grant = direct.grant,
		read_grant = direct.read_grant, key = direct.key, paid = direct.paid,
		state_account = direct.state_account, state_grant = direct.state_grant}
	fixture: Resend_Fixture
	env := resend_workflow_environment()
	flowrun.native_ignore_sigpipe()
	posix.signal(.SIGINT, resend_stop)
	posix.signal(.SIGTERM, resend_stop)
	env.cancel = &resend_cancel
	defer when RESEND_FIXTURE {cert_store.destroy(&fixture.roots)}
	if !resend_setup_fixture(&fixture, &env) {return resend_exit(.Denied)}
	reply := rh.resend_preview(&env, view, grant, preview)
	defer exec.reply_destroy(&reply)
	if len(reply.bytes) != 0 && (!pdfcli.write_all(.Out, string(reply.bytes)) || !pdfcli.write_all(.Out, "\n")) {
		return service_error("noko: resend: output unavailable\n", 1)
	}
	return resend_exit(reply.status)
}

@(private)
resend_workflow_environment :: proc() -> exec.Environment {
	return {home = os.get_env("HOME", context.temp_allocator),
		deadline = time.tick_add(time.tick_now(), 30 * time.Second)}
}

@(private)
resend_workflow_bind :: proc(view: fp.Resend_View, grant: ^rh.Resend_Grant, preview: rh.Native_Connector_Preview,
                             fresh: bool) -> ([32]u8, bool) {
	if grant == nil {return {}, false}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	fixture: Resend_Fixture
	env := resend_workflow_environment()
	defer when RESEND_FIXTURE {cert_store.destroy(&fixture.roots)}
	if !resend_setup_fixture(&fixture, &env) {return {}, false}
	identity, checked := rh.resend_identity(&env, view, grant^, preview, fresh)
	if !checked || identity == {} {return {}, false}
	return identity, true
}

@(private)
resend_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if dispatch == nil || dispatch.grant == nil || dispatch.op != .Resend {return 0, .Refused}
	view, typed := dispatch.view.(fp.Resend_View)
	grant, authorized := dispatch.grant.service.(rh.Resend_Grant)
	if !typed || !authorized {return 0, .Refused}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, block_allocator = allocator, array_allocator = allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	context.allocator = allocator
	fixture: Resend_Fixture
	env := resend_workflow_environment()
	defer when RESEND_FIXTURE {cert_store.destroy(&fixture.roots)}
	if !resend_setup_fixture(&fixture, &env) {return 0, .Refused}
	work := rh.Resend_Work{connector = dispatch.connector, cancel = dispatch.cancel, deadline = dispatch.deadline,
		live_ctx = dispatch.live_ctx, live = dispatch.live, active = dispatch.active}
	return rh.resend_work(&env, view, grant, &work, out)
}

@(private)
resend_operation_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operation" {
		row := spec.get(spec.resolve(args[0]))
		if row.id == .Invalid {return service_error("noko: resend: unknown operation\n", 2), true}
		buffer: [8192]u8
		text, ok := operator.render_service(row.qualified, buffer[:])
		if !ok {return 1, true}
		return help_write(string(text)), true
	}
	if len(args) != 2 || args[0] != "--help" || args[1] != "--operations" {return 0, false}
	for id in spec.ID {
		row := spec.get(id)
		if row.id == .Invalid {continue}
		entry, found := operator.service_lookup(row.qualified)
		if !found || !pdfcli.write_all(.Out, entry.id) || !pdfcli.write_all(.Out, "\n") ||
					!pdfcli.write_all(.Out, entry.syntax) || !pdfcli.write_all(.Out, "\n") {return 1, true}
	}
	return 0, true
}
