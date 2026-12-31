#+build darwin
package runhost

import "core:mem"
import "core:time"
import "core:sync"
import "core:sys/posix"
import spec "../connectors/googleservice/spec"
import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"

@(private)
Native_Slot :: struct {
	adapter: Native_Adapter,
	grant: Native_Grant,
	cancel: Native_Cancel,
	gate: sync.Mutex,
	revoked: bool, // protected by gate
	op: fpl.Native_Op,
	view: fpl.Native_View,
	identity: [32]u8,
	deadline: time.Tick,
	connector: Native_Connector_Dispatch,
	gmail: Native_Gmail_Config,
	job: ^fr.Job, // worker only; borrowed through join
	token: u64, // worker only
}

@(private)
native_view_at :: proc(s: ^Session, step: u32) -> (fpl.Native_Op, fpl.Native_View, bool) {
	if !s.is_native || !s.admitted.has {return .Invalid, nil, false}
	handle := &s.admitted.handle
	row, found := fpl.step(handle, fpl.Step_Index(step))
	if !found || row.role != .Ordinary || row.route == .Fanout {return .Invalid, nil, false}
	op, view, typed := fpl.native(handle, row.node)
	if !typed {return .Invalid, nil, false}
	if home, is_home := view.(fpl.Home_View); is_home {
		bound, ok := native_bind_home(s, home, s.native_grant.home)
		if !ok || !fpl.native_home_matches(op, bound.operation) {return .Invalid, nil, false}
		view = bound
	}
	return op, view, true
}

// Called on the verified head under the resume owner, before Recover can
// rotate a reservation. A dispatch or a native receipt is recovery evidence,
// even if the approval is no longer fresh.
@(private)
native_resume_admission :: proc(s: ^Session) -> bool {
	if s.admitted.natives != 1 {return true}
	head := s.head
	sched := &head.scheduler
	if !sched.admitted || sched.phase != .Running || sched.has_wave {return true}
	step: u32
	switch head.active_n {
	case 0:
		if sched.live_n != 0 || !sched.has_ready || sched.used >= sched.limit {return true}
		step = sched.ready
	case 1:
		entry := head.active[0]
		if entry.phase != .Reserved || entry.key.ticket.wave != 0 || entry.key.ticket.item != 0 {return true}
		step = entry.key.ticket.step
	case:
		return true
	}
	if step >= u32(s.plan.n_steps) || sched.used > len(head.receipts) {return false}
	if fr.plan_node_kind(s.plan, step) != .Plugin {return true}
	op, view, typed := native_view_at(s, step)
	if !typed {return false}
	#partial switch native in view {
	case fpl.Wrike_View:
		if native.operation != .Tasks_Create {return true}
	case fpl.Resend_View:
		if native.operation != .Emails_Batch && native.operation != .Emails_Update {return true}
	case fpl.Gmail_View:
		if op != .Gmail_Draft_Create {return true}
	case:
		return true
	}
	for receipt in head.receipts[:sched.used] {
		if receipt.disposition != rs.Disposition.Absent && receipt.ticket.step == step {return true}
	}
	return native_dispatch_allowed(s, step, fresh = true)
}

// The coordinator also calls this after a result is staged. Only worker
// preparation and first-launch resume admission require an unused approval.
// Publication checks the same seal and live binding after consumption.
@(private)
native_dispatch_allowed :: proc(s: ^Session, step: u32, fresh := false, gmail: ^Native_Gmail_Config = nil, service: ^Service_Config = nil) -> bool {
	if !s.native_live {return false}
	if _, _, ok := native_view_at(s, step); !ok {return false}
	sampled: Service_Config
	id, valid := native_config(s, &s.native_grant, fresh, gmail, &sampled)
	if !valid || id != s.native_identity || sampled != s.native_service {return false}
	if service != nil {service^ = sampled}
	return true
}

@(private)
native_prepare :: proc(s: ^Session, index: int, ticket: fr.Ticket) -> (fr.Command_Worker, bool) {
	mail: Native_Gmail_Config
	service: Service_Config
	if ticket.wave != 0 || ticket.item != 0 || ticket.serial == 0 || ticket.run_id != s.identity.run_id ||
	   !native_dispatch_allowed(s, ticket.step, fresh = true, gmail = &mail, service = &service) {return {}, false}
	op, view, known := native_view_at(s, ticket.step)
	if !known {return {}, false}
	// Anchor before sampling the integer clock. Converting its remaining
	// budget to a tick must not give the worker back the fractional millisecond.
	anchor := time.tick_now()
	sample, lost := current_sample(s)
	left, ok := fr.remaining_ms(s.header.start_ms, sample.now_ms, s.header.deadline_ms)
	if lost || sample.cancel || !ok || left <= 1 {return {}, false}
	adapter := s.platform.public_native
	id := mail.identity
	is_gmail := fpl.gmail_operation(op)
	is_service := fpl.native_service_operation(op)
	if is_service {
		id = service.binding
	} else if !is_gmail {
		live: bool
		id, live = adapter.identity(adapter.ctx, op, view)
		if !live || id == {} || s.native_grant.home != {} && id != s.native_grant.home {return {}, false}
	}
	connector: Native_Connector_Dispatch
	preview, pinned := mail.preview, is_gmail
	google_view, is_google := view.(fpl.Google_Service_View)
	google_write := is_google && spec.get(google_view.operation).mutation
	if google_write {preview, pinned = native_connector_preview_at(s, fpl.Step_Index(ticket.step))}
	if is_service {preview, pinned = service.preview, service.binding != {}}
	if is_gmail || google_write || is_service {
		info: posix.stat_t
		if !pinned || ticket.run_id != s.identity.run_id || ticket.serial == 0 || ticket.item != 0 ||
		   s.host_fd < 0 || posix.fstat(posix.FD(s.host_fd), &info) != .OK {return {}, false}
		if is_service {
			step, found := fpl.step(&s.admitted.handle, fpl.Step_Index(ticket.step))
			if !found || step.id != preview.step || s.identity.policy == {} || info.st_ino == 0 {return {}, false}
		}
		connector = {preview = preview, policy = s.identity.policy, device = u64(info.st_dev),
		             inode = u64(info.st_ino), ticket = ticket}
	}
	grant := s.native_grant
	if search, is_search := view.(fpl.Public_Search_View); is_search {
		grant = {}
		for i in 0..<search.provider_count {grant.providers += {search.providers[i]}}
	} else {
		grant.providers = {}
	}
	budget := time.Duration(left-1) * time.Millisecond
	if is_gmail || op == .Gmail_Action {budget = min(budget, GMAIL_INVOCATION_LIMIT)}
	slot := &s.steps.native[index]
	slot^ = {adapter = adapter, grant = grant, op = op, view = view, identity = id,
		deadline = time.tick_add(anchor, budget), connector = connector, gmail = mail}
	return {ctx = slot, run = native_work, stop = native_stop}, true
}

@(private)
native_stop :: proc(ctx: rawptr) {
	slot := (^Native_Slot)(ctx)
	sync.mutex_lock(&slot.gate)
	defer sync.mutex_unlock(&slot.gate)
	slot.revoked = true
	slot.adapter.cancel(slot.adapter.ctx, &slot.cancel)
}

@(private)
native_slot_active :: proc(slot: ^Native_Slot) -> bool {
	return !slot.revoked && slot.token != 0 && fr.job_token(slot.job) == slot.token &&
	       !fr.job_cancelled(slot.job) && time.tick_diff(time.tick_now(), slot.deadline) > 0
}

@(private)
native_job_active :: proc(ctx: rawptr) -> bool {
	slot := (^Native_Slot)(ctx)
	sync.mutex_lock(&slot.gate)
	defer sync.mutex_unlock(&slot.gate)
	return native_slot_active(slot)
}

@(private)
native_job_live :: proc(ctx: rawptr) -> bool {
	return native_job_check((^Native_Slot)(ctx)) == .Ok
}

@(private)
native_job_check :: proc(slot: ^Native_Slot) -> Native_Result {
	if !native_job_active(slot) {return .Stopped}
	// Inspect outside the gate. Stop must reach the slot while inspection or
	// I/O is blocked, and binding must never recurse into this callback.
	allowed: bool
	if view, gmail := slot.view.(fpl.Gmail_View); gmail {
		binding, valid := native_gmail_binding(slot.adapter.gmail, slot.op, view)
		allowed = valid && binding == slot.gmail.binding
	} else if fpl.native_service_operation(slot.op) {
		boundary := slot.adapter.services
		id, valid := boundary.bind(boundary.ctx, slot.op, slot.view, &slot.grant.service, slot.connector.preview, false)
		allowed = valid && id == slot.identity
	} else {
		id, valid := slot.adapter.identity(slot.adapter.ctx, slot.op, slot.view)
		allowed = valid && id == slot.identity
	}
	sync.mutex_lock(&slot.gate)
	defer sync.mutex_unlock(&slot.gate)
	if !native_slot_active(slot) {return .Stopped}
	if !allowed {
		slot.revoked = true
		return .Refused
	}
	return .Ok
}

@(private)
native_work :: proc(ctx: rawptr, job: ^fr.Job) {
	started := time.tick_now()
	slot := (^Native_Slot)(ctx)
	slot.job, slot.token = job, fr.job_token(job)
	is_service := fpl.native_service_operation(slot.op)
	start := native_job_check(slot)
	if start != .Ok {
		if is_service && start == .Refused {
			fr.job_command_lost(job, true)
		} else {
			if is_service {job.nonlaunch = true}
			fr.job_command_stopped(job)
		}
		return
	}
	dst: [fr.MAX_RESULT_BYTES]u8
	defer mem.zero_explicit(&dst, size_of(dst))
	n: int
	result: Native_Result
	if view, gmail := slot.view.(fpl.Gmail_View); gmail {
		n, result = native_gmail_work(slot, view, started, dst[:])
	} else {
		dispatch := Native_Dispatch{
			op = slot.op, view = slot.view, grant = &slot.grant, started = started, deadline = slot.deadline,
			live_ctx = slot, live = native_job_live, active = native_job_active, cancel = &slot.cancel, connector = slot.connector,
		}
		if is_service {
			dispatch.service_binding = slot.identity
			if fpl.native_social_operation(slot.op) {dispatch.binding = slot.identity}
			boundary := slot.adapter.services
			n, result = boundary.run(boundary.ctx, &dispatch, dst[:], context.allocator)
		} else {
			n, result = slot.adapter.run(slot.adapter.ctx, &dispatch, dst[:], context.allocator)
		}
	}
	if result == .Lost {
		fr.job_command_lost(job, false)
		return
	}
	if is_service {
		switch result {
		case .Stopped:
			job.nonlaunch = true
			fr.job_command_stopped(job)
			return
		case .Refused:
			fr.job_command_lost(job, true)
			return
		case .Failed:
			message := `{"reason":"service_workflow_failed"}`
			fr.job_command_done(job, transmute([]u8)message, true)
			return
		case .Ok, .Lost:
		}
	}
	live := native_job_live(slot)
	valid_result := n > 0 && n <= fr.result_limit(.Plugin, 0)
	if is_service && valid_result {valid_result = fr.result_valid(.Plugin, 0, dst[:n])}
	if (slot.op == .Home_Service || slot.connector.ticket.serial != 0) && result == .Ok && (!live || !valid_result) {
		fr.job_command_lost(job, false)
		return
	}
	if !live || result == .Stopped {fr.job_command_stopped(job); return}
	if result == .Ok && valid_result {
		fr.job_command_done(job, dst[:n], false)
		return
	}
	message := `{"reason":"public_workflow_failed"}`
	if fpl.gmail_operation(slot.op) {message = `{"reason":"gmail_workflow_failed"}`}
	if slot.op == .Google_Service {message = `{"reason":"google_service_failed"}`}
	if slot.grant.home != {} {message = `{"reason":"home_assistant_failed"}`}
	fr.job_command_done(job, transmute([]u8)message, true)
}
