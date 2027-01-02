package runhost

import "core:time"
import resend "../connectors/resend/execution"
import model "../connectors/resend/model"
import spec "../connectors/resend/spec"
import writer "../connectors/resend/writer"
import transport "../connectors/transport"
import fpl "../flowplan"

resend_selection :: proc(view: fpl.Resend_View, grant: Resend_Grant, preview: bool = false) ->
				(spec.Selection, resend.Input_Digests, bool) {
	if !fpl.resend_view_valid(view) || view.operation != grant.operation || view.account != grant.account {
		return {}, {}, false
	}
	row := spec.get(view.operation)
	selection := spec.Selection{
		id = row.id, account = view.account, role = row.role, grant = grant.grant, mode = .Execute,
		target = view.target, attachment = view.attachment, before = view.before, after = view.after, limit = view.limit,
		input = view.input, output = view.output, headers = view.headers, body = view.body,
		read_grant = grant.read_grant, create_grant = grant.create_grant,
		headers_grant = grant.headers_grant, body_grant = grant.body_grant,
		paid = grant.paid, key = grant.key, intent = grant.apply, confirm = grant.confirm,
		state_account = grant.state_account, state_grant = grant.state_grant,
	}
	if row.role == .Writer {
		selection.mode = .Plan if preview else .Apply
	} else if preview || selection.intent != "" || selection.confirm != "" {return {}, {}, false}
	if !spec.operation_valid(&selection) {return {}, {}, false}
	if row.role == .Writer && (grant.create_grant != "" || grant.body_grant != "" || grant.headers_grant != "") ||
				row.kind == .Verify && (grant.read_grant != "" || grant.create_grant != "") ||
				row.role == .Reader && (grant.body_grant != "" || grant.headers_grant != "") ||
				row.role == .Reader && row.kind != .Download && (grant.read_grant != "" || grant.create_grant != "") {
		return {}, {}, false
	}
	digests, good := resend.parse_digests(view.input_sha256, view.headers_sha256, view.body_sha256)
	return selection, digests, good
}

@(private)
Resend_Preview_Storage :: struct {
	snapshot: [2 * CATALOG_SNAPSHOT_MAX]u8,
	source, instance: [64]u8,
}

@(private)
resend_preview_context :: proc(c: Native_Connector_Preview, buf: ^Resend_Preview_Storage) -> (writer.Preview_Context, bool) {
	if c.source == {} || c.instance == {} || !catalog_coord_valid(c.snapshot) || !catalog_id_valid(c.step) {
		return {}, false
	}
	snapshot: [CATALOG_SNAPSHOT_MAX]u8
	n, ok := catalog_snapshot_encode(c.snapshot, &snapshot)
	if !ok {return {}, false}
	source, instance := c.source, c.instance
	return {model.hex_write(buf.source[:], source[:]), model.hex_write(buf.snapshot[:], snapshot[:n]),
		model.hex_write(buf.instance[:], instance[:]), NATIVE_CATALOG_OWNER, c.step}, true
}

// Call only after the catalog reader has checked the exact selected snapshot
// and its ordinary native step. Preview performs local validation only.
resend_preview :: proc(env: ^resend.Environment, view: fpl.Resend_View, grant: Resend_Grant,
                       pinned: Native_Connector_Preview) -> resend.Reply {
	if env == nil {return {status = .Denied}}
	args, digests, selected := resend_selection(view, grant, preview = true)
	text: Resend_Preview_Storage
	preview, encoded := resend_preview_context(pinned, &text)
	if !selected || !encoded {return {status = .Denied}}
	return resend.execute(env, &args, preview = preview, digests = digests)
}

// Reconstruct the same authority at stored-run admission or reopen. Fresh
// admission additionally requires a live, unused mutation approval.
resend_identity :: proc(env: ^resend.Environment, view: fpl.Resend_View, grant: Resend_Grant,
                        pinned: Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if env == nil {return {}, false}
	args, digests, selected := resend_selection(view, grant)
	text: Resend_Preview_Storage
	preview, encoded := resend_preview_context(pinned, &text)
	if !selected || !encoded {return {}, false}
	return resend.native_identity(env, &args, digests, preview, fresh)
}

Resend_Work :: struct {
	connector: Native_Connector_Dispatch,
	cancel: ^Native_Cancel,
	deadline: time.Tick,
	live_ctx: rawptr,
	live: proc(rawptr) -> bool,
	active: proc(rawptr) -> bool,
}

// The existing native worker owns the live callback and cancellation state.
resend_work :: proc(env: ^resend.Environment, view: fpl.Resend_View, grant: Resend_Grant,
                    work: ^Resend_Work, out: []u8) -> (int, Native_Result) {
	args, digests, selected := resend_selection(view, grant)
	if !selected || env == nil || work == nil || work.cancel == nil || work.deadline == {} ||
				work.live == nil || work.active == nil || len(out) == 0 {return 0, .Refused}
	if !work.active(work.live_ctx) || transport.cancelled((^transport.Cancel)(work.cancel)) ||
				time.tick_diff(time.tick_now(), work.deadline) <= 0 {return 0, .Stopped}
	if !work.live(work.live_ctx) {return 0, .Refused}
	pinned := work.connector
	ticket := pinned.ticket
	if ticket.run_id == 0 || ticket.serial == 0 || ticket.item != 0 || ticket.wave != 0 ||
				pinned.policy == {} || pinned.inode == 0 {return 0, .Refused}
	text: Resend_Preview_Storage
	preview, encoded := resend_preview_context(pinned.preview, &text)
	if !encoded {return 0, .Refused}
	numbers := [3]u64be{u64be(pinned.device), u64be(pinned.inode), u64be(ticket.run_id)}
	stamp := [2]u64be{u64be(ticket.step), u64be(ticket.serial)}
	run_buf: [48]u8
	stamp_buf: [32]u8
	workflow := writer.Dispatch_Context{
		preview = preview, authority = pinned.policy,
		run = model.hex_write(run_buf[:], (cast(^[24]u8)&numbers)[:]),
		ticket = model.hex_write(stamp_buf[:], (cast(^[16]u8)&stamp)[:]),
	}
	binding := Resend_Work_Environment{env, work}
	active := env^
	active.deadline, active.cancel = work.deadline, (^transport.Cancel)(work.cancel)
	if env.deadline != {} && time.tick_diff(env.deadline, active.deadline) > 0 {active.deadline = env.deadline}
	active.ctx, active.live, active.now, active.active = &binding, resend_work_live, resend_work_clock, resend_work_active
	result := resend.execute(&active, &args, dispatch = workflow, digests = digests)
	defer resend.reply_destroy(&result)
	#partial switch result.status {
	case .Stopped: return 0, .Stopped
	case .Outcome_Unknown: return 0, .Lost
	case .Denied, .Invalid: return 0, .Refused
	case .Ok:
		if len(result.bytes) == 0 || len(result.bytes) > len(out) || !resend_work_live(&binding) {
			if args.role == .Writer || spec.get(args.id).kind == .Download || args.id == .Verify {return 0, .Lost}
			return 0, .Failed
		}
		return copy(out, result.bytes), .Ok
	case: return 0, .Failed
	}
}

@(private)
Resend_Work_Environment :: struct {
	outer: ^resend.Environment,
	work: ^Resend_Work,
}

@(private)
resend_work_live :: proc(ctx: rawptr) -> bool {
	state := (^Resend_Work_Environment)(ctx)
	return resend_work_active(ctx) && state.work.live(state.work.live_ctx) &&
		(state.outer.live == nil || state.outer.live(state.outer.ctx))
}

@(private)
resend_work_active :: proc(ctx: rawptr) -> bool {
	state := (^Resend_Work_Environment)(ctx)
	return !transport.cancelled((^transport.Cancel)(state.work.cancel)) &&
		time.tick_diff(time.tick_now(), state.work.deadline) > 0 &&
		(state.outer.deadline == {} || time.tick_diff(time.tick_now(), state.outer.deadline) > 0) &&
		state.work.active(state.work.live_ctx) &&
		(state.outer.active == nil || state.outer.active(state.outer.ctx))
}

@(private)
resend_work_clock :: proc(ctx: rawptr) -> i64 {
	state := (^Resend_Work_Environment)(ctx)
	if state.outer.now != nil {return state.outer.now(state.outer.ctx)}
	return time.time_to_unix(time.now())
}
