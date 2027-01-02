package main

import "base:runtime"
import "core:fmt"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import wrike "../../connectors/wrike"
import reader "../../connectors/wrike/reader"
import spec "../../connectors/wrike/spec"
import writer "../../connectors/wrike/writer"
import flowrun "../../flowrun"
import sp "../../specialist"
import host "../../specialisthost"

@(private)
tracker_mutation :: proc(c: ^Tracker_CLI, e: host.Tracker_Event, a: mem.Allocator) -> (wrike.Tracker_Mutation, bool) {
	if !writer.valid_correlation(e.id) || !utf8.valid_string(e.payload) {return {}, false}
	local, known := sp.parse_state(e.lifecycle)
	if !known {return {}, false}
	change := writer.Change{
		correlation = e.id, description = sp.tracker_prefix(e.payload, sp.TRACKER_DESCRIPTION_SCALARS),
	}
	if e.operation == "ownership" {
		if e.remote != "" {return {}, false}
		change.op, change.target = .Tasks_Create, {.Folder, c.scope.folder}
		change.title = sp.tracker_prefix(e.payload, sp.TRACKER_TITLE_SCALARS)
	} else {
		if e.operation != e.lifecycle || !spec.identifier(e.remote) {return {}, false}
		change.op, change.target = .Tasks_Update, {.Task, e.remote}
		status := c.policy.config.statuses[sp.tracker_lifecycle(local)]
		if status == "" {return {}, false}
		if reader.status_valid(status) {change.status = status} else {change.custom_status = status}
	}
	stamp: [160]u8
	source := fmt.bprintf(stamp[:], "%s/%d/%d/%s", e.id, e.seq, e.version, e.operation)
	payload := host.request_hash(source, e.payload)
	seal := host.request_hash(c.scope.policy, string(payload[:]))
	hex, err := make([]u8, 64, a)
	if err != nil {return {}, false}
	return {c.profile, wrike.hex(seal[:], hex), e.id, change}, true
}

@(private)
tracker_proof :: proc(e: host.Tracker_Event) -> (wrike.Tracker_Proof, bool) {
	p := wrike.Tracker_Proof{issued = e.issued, expires = e.expires}
	ok := wrike.parse_hex(e.intent, p.id[:]) && wrike.parse_hex(e.confirmation, p.confirmation[:]) &&
	      wrike.parse_hex(e.fingerprint, p.fingerprint[:]) && p.id != {}
	return p, ok
}

@(private)
tracker_connector_selected :: proc(args: []string) -> bool {
	for arg in args {
		if arg == "--tracker-event" || strings.has_prefix(arg, "--tracker-event=") ||
		   arg == "--tracker-policy" || strings.has_prefix(arg, "--tracker-policy=") {return true}
	}
	return false
}

@(private)
tracker_connector_main :: proc(args: []string) -> int {
	if len(args) < 2 {return wrike_error("invalid tracker arguments")}
	op := spec.resolve_cli(args[0])
	if op != .Tasks_Create && op != .Tasks_Update {return wrike_error("invalid tracker operation")}
	required := bit_set[Tracker_Option]{.Event, .Policy, .Account, .Grant}
	opt, seen, parsed := tracker_flags(args[1:], required + {.State, .Reader, .Reader_Grant, .Plan, .Apply, .Confirm})
	mode := seen & {.Plan, .Apply, .Confirm}
	read := seen & {.Reader, .Reader_Grant}
	if !parsed || !(required <= seen) || mode != {.Plan} && mode != {.Apply, .Confirm} ||
	   !writer.valid_correlation(opt[.Event]) || opt[.Grant] != spec.get(op).name ||
	   read != {} && (read != {.Reader, .Reader_Grant} || opt[.Reader_Grant] != "tasks.list") {
		return wrike_error("invalid tracker arguments or grant")
	}
	id: wrike.Intent_ID
	confirmation: wrike.Digest
	applying := .Apply in seen
	if applying && (!wrike.parse_hex(opt[.Apply], id[:]) || !wrike.parse_hex(opt[.Confirm], confirmation[:])) {
		return wrike_error("invalid tracker intent or confirmation")
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	root, rooted := tracker_root(opt[.State], a)
	if !rooted {return wrike_error("unsafe tracker state path")}
	flowrun.native_ignore_sigpipe()
	if !flowrun.darwin_arm(nil) {return wrike_error("cannot install signal handlers", 1)}
	defer flowrun.darwin_disarm(nil)
	c: Tracker_CLI
	if reason := tracker_cli_open(&c, root, opt[.Policy], "", nil, a, opt[.Account], opt[.Reader]); reason != "" {
		return wrike_error(reason, 3)
	}
	defer tracker_cli_close(&c)
	store, status := host.open_store(root, .Write, catalog_directory)
	if status != .Ok {return wrike_error(job_status_text(status), 3)}
	defer host.close_store(&store)
	e, looked := host.tracker_head(&store, c.scope)
	if looked != .Ok || e.id != opt[.Event] {return wrike_error("tracker event is not the unresolved head", 3)}
	m, valid := tracker_mutation(&c, e, a)
	if !valid || m.change.op != op {return wrike_error("tracker event cannot use that operation", 3)}
	if !applying && e.state == "approved" && wrike.unix_now(&c.wrike.env) >= e.expires {
		if retired := tracker_retire_expired(&c, &store, e); retired != .Ok {return wrike_error(job_status_text(retired), 3)}
		e, looked = host.tracker_head(&store, c.scope)
		if looked != .Ok || e.id != opt[.Event] {return wrike_error("tracker head changed", 3)}
	}
	if e.state != "pending" {return wrike_error("tracker event does not accept a new approval", 3)}
	tracker_env_deadline(&c)
	if !applying {
		p, result := wrike.tracker_preview(&c.wrike.env, &m)
		after, verified := host.tracker_head(&store, c.scope)
		if result != .Planned || verified != .Ok || after != e {return wrike_error("tracker preview refused", 3)}
		return tracker_preview_reply(&c, e, &m, &p, a)
	}
	// No read session or write session is opened by apply. Acquire the
	// control lease only after authenticating the original signed plan.
	proof, verified := wrike.tracker_approval(&c.wrike.env, &m, id, confirmation)
	if !verified {return wrike_error("tracker approval refused", 3)}
	lease, acquired := tracker_lease_acquire(&store, TRACKER_CONTROL_LEASE)
	if acquired != .Ok {return wrike_error(job_status_text(acquired), 3)}
	c.store, c.lease = &store, lease
	fingerprint: [64]u8
	approved := proof.checked
	status = host.tracker_approve(&store, lease, c.scope, e,
		{opt[.Apply], opt[.Confirm], wrike.hex(proof.fingerprint[:], fingerprint[:]), proof.issued, proof.expires, approved},
		&c, tracker_verify_now)
	if status != .Ok {
		if released := tracker_lease_release(&store, lease); released != .Ok && released != .Lease_Held {
			service_error("noko connector wrike: tracker control lease cleanup failed\n", 3)
		}
		return wrike_error(job_status_text(status), 3)
	}
	return help_write(fmt.tprintf("{{\"state\":\"approved\",\"eventId\":\"%s\",\"expires\":%d}}\n", e.id, proof.expires))
}

@(private)
tracker_preview_reply :: proc(c: ^Tracker_CLI, e: host.Tracker_Event, m: ^wrike.Tracker_Mutation,
                              p: ^wrike.Preview, a: mem.Allocator) -> int {
	marker, made := writer.marker(e.id, a)
	body, _ := m.change.description.?
	description, joined := strings.concatenate({marker, " ", body}, a)
	if !made || joined != nil {return wrike_error(OUT_OF_MEMORY, 1)}
	intent: [32]u8
	confirmation: [64]u8
	out, err := json.marshal(struct {
		id, confirmation, operation, eventId, taskId, principal, owner, folder, target, host, account, reader: string,
		title, description, status, customStatus: string,
		sequence, version, issued, expires: i64,
	}{
		wrike.hex(p.id[:], intent[:]), wrike.hex(p.confirmation[:], confirmation[:]), spec.get(p.operation).name,
		e.id, c.scope.task, c.scope.principal, sp.RUNNER_OWNER, c.scope.folder, p.target.id, c.scope.host,
		c.scope.account, c.policy.accounts.reader, m.change.title, description, m.change.status, m.change.custom_status,
		e.seq, e.version, p.issued, p.expires,
	}, {}, a)
	if err != nil {return wrike_error(OUT_OF_MEMORY, 1)}
	return help_write(wrike_line(string(out)))
}

@(private)
tracker_retire_expired :: proc(c: ^Tracker_CLI, store: ^host.Store, e: host.Tracker_Event) -> host.Status {
	lease, acquired := tracker_lease_acquire(store, TRACKER_CONTROL_LEASE)
	if acquired != .Ok {return acquired}
	c.store, c.lease = store, lease
	now := tracker_verify_now(c)
	status := host.tracker_expire(store, lease, c.scope, e, now)
	released := tracker_lease_release(store, lease)
	c.store, c.lease = nil, {}
	return status if status != .Ok else released
}

@(private)
TRACKER_CALL_LEASE_TTL :: 40

// lifetime: delivery uses the caller's synchronous Wrike invocation. It does
// not leave a callback running when returning to the specialist service.
@(private)
Tracker_Delivery :: struct {
	c: ^Tracker_CLI,
	event: host.Tracker_Event,
	proof: wrike.Tracker_Proof,
}

@(private)
tracker_marker_absent :: proc(data: rawptr) -> bool {
	d := (^Tracker_Delivery)(data)
	return wrike.tracker_unconsumed(&d.c.wrike.env, d.proof)
}

@(private)
tracker_marker_commit :: proc(data, marker_data: rawptr, last_seen: i64, mark: proc(rawptr) -> bool) -> bool {
	d := (^Tracker_Delivery)(data)
	c := d.c
	return host.tracker_consume(c.store, c.lease, c.scope, d.event, last_seen, marker_data, mark)
}

// Called only by serve after the job attempt, or when the queue is idle.
// The lease is extended for bounded synchronous IO. The native HTTP client
// joins its transport workers before returning.
@(private)
tracker_deliver :: proc(c: ^Tracker_CLI) -> (string, host.Status) {
	tracker_env_deadline(c)
	if tracker_verify_now(c) < 0 {return "", .Conflict}
	e, status := host.tracker_head(c.store, c.scope)
	if status != .Ok || e.seq == 0 {return "", status}
	if e.state == "quarantined" || e.state == "permanent_failure" {return "", .Ok}
	d := Tracker_Delivery{c, e, {}}
	if e.intent != "" {
		ok := false
		d.proof, ok = tracker_proof(e)
		if !ok {return "", .Foreign_Store}
	}
	if e.state == "claimed" || e.state == "delivering" {
		if status = host.tracker_recover(c.store, c.lease, c.scope, e, &d, tracker_marker_absent); status != .Ok {return "", status}
		e, status = host.tracker_head(c.store, c.scope)
		if status != .Ok {return "", status}
		d.event = e
	}
	if e.state == "approved" {
		now := tracker_verify_now(c)
		if now < e.observed {return "", .Invalid_Transition}
		if now >= e.expires {return "", host.tracker_expire(c.store, c.lease, c.scope, e, now)}
	}
	if e.operation != "ownership" && e.remote == "" {
		if e.state == "uncertain" {return "", .Ok}
		return "", host.tracker_failure(c.store, c.lease, c.scope, e, "uncertain")
	}
	if e.state == "pending" {return "", .Ok}
	if e.state != "approved" && e.state != "uncertain" {return "", .Delivery_Fence}
	if e.intent == "" {return "", .Ok}
	lifecycle, known := sp.parse_state(e.lifecycle)
	if !known || (e.operation != "ownership" && c.policy.config.statuses[sp.tracker_lifecycle(lifecycle)] == "") {
		if e.state == "uncertain" {return "", .Ok}
		return "", host.tracker_failure(c.store, c.lease, c.scope, e, "permanent_failure")
	}
	m, built := tracker_mutation(c, e, context.temp_allocator)
	if !built {return "", .Store_Failed}
	if status = host.renew_lease(c.store, c.lease.name, c.lease.holder, c.lease.generation, TRACKER_CALL_LEASE_TTL);
	   status != .Ok {return "", status}
	tracker_env_deadline(c)

	r: wrike.Receipt
	if e.state == "approved" {
		now := tracker_verify_now(c)
		if now < e.observed {return "", .Invalid_Transition}
		if status = host.tracker_claim(c.store, c.lease, c.scope, e, now); status != .Ok {return "", status}
		e, status = host.tracker_head(c.store, c.scope)
		if status != .Ok || e.state != "claimed" {return "", status}
		d.event = e
		tracker_fixture_cut("claimed")
		sync_fault := tracker_marker_sync_fault()
		r = wrike.tracker_dispatch(&c.wrike.env, &m, d.proof, e.observed, &d, tracker_marker_commit,
		                           proc(_: rawptr) {tracker_fixture_cut("before-send")}, sync_fault)
		tracker_fixture_cut("before-settlement")
	} else {
		r = wrike.tracker_reconcile(&c.wrike.env, &m, d.proof)
	}
	current, read := host.tracker_head(c.store, c.scope)
	if read != .Ok {return "", read}
	if current.id != d.event.id || current.intent != d.event.intent {return "", .Delivery_Fence}
	if !tracker_policy_live(c) {return "", .Delivery_Fence}
	#partial switch r.state {
	case .Completed:
		if tracker_verify_now(c) < 0 {return "", .Delivery_Fence}
		id := string(r.id[:r.id_size])
		status = host.tracker_delivered(c.store, c.lease, c.scope, current, id)
		if status == .Conflict {
			// A receipt cannot take a remote ID from another task. Rechecking
			// that receipt leaves the same event pending without a second write.
			if current.state == "uncertain" {return "", .Ok}
			if current.state == "delivering" {
				return "", host.tracker_failure(c.store, c.lease, c.scope, current, "uncertain")
			}
		}
		return current.id if status == .Ok else "", status
	case .Pre_Send:
		return "", host.tracker_failure(c.store, c.lease, c.scope, current, "pre_send_failure")
	case .Rejected:
		return "", host.tracker_failure(c.store, c.lease, c.scope, current, "permanent_failure")
	case:
		if current.state == "uncertain" {return "", .Ok}
		return "", host.tracker_failure(c.store, c.lease, c.scope, current, "uncertain")
	}
}

@(private)
tracker_serve_pass :: proc(ctx: ^Spec_Context, c: ^Tracker_CLI, lease: ^Spec_Lease,
                           once: bool, report: ^Spec_Report) -> string {
	if !spec_lease_renew(lease, true) {return job_status_text(.Lease_Held)}
	if !tracker_policy_live(c) {return "tracker policy or lease changed"}
	if status := host.tracker_settle_cancelled(c.store, c.scope); status != .Ok {return job_status_text(status)}
	dispatch, found := host.tracker_dispatchable(c.store, c.scope)
	if found != .Ok {return job_status_text(found)}
	if dispatch != "" && !flowrun.darwin_signal_requested() {
		held, stop := spec_service_job(ctx, c.store, lease, dispatch)
		if stop != "" {return stop}
		if once && held != "" {return held}
		if once && held == "" {
			task, status := host.task_read(c.store, c.scope.task)
			if status != .Ok {return job_status_text(status)}
			if task.owner == sp.RUNNER_OWNER {
				if added, err := append(&report.executed, c.scope.task); added != 1 || err != nil {return OUT_OF_MEMORY}
			}
		}
	}
	if flowrun.darwin_signal_requested() {return ""}
	if once {
		if reserve(&report.delivered, 1) != nil {return OUT_OF_MEMORY}
	}
	event, status := tracker_deliver(c)
	if status != .Ok {return job_status_text(status)}
	if once && event != "" {
		if added, err := append(&report.delivered, event); added != 1 || err != nil {return OUT_OF_MEMORY}
	}
	return ""
}

@(private)
specialist_tracker_serve :: proc(ctx: ^Spec_Context, once: bool) -> int {
	// Unlike Matrix, tracker delivery has no inbox or provider cursor.
	if ctx.command.present & {.Cursor, .Limit, .Workflow, .Specialist_Config, .Variables} != {} {
		return job_error("Wrike transport has no intake options")
	}
	text, read := job_read_config(spec_joined(ctx.cwd, ctx.command.values[.Transport_Config]))
	if !read {return job_error("cannot read transport config")}
	a := context.temp_allocator
	config, parsed := tracker_config(text, a)
	if !parsed {return job_error("Wrike transport is not supported")}
	c: Tracker_CLI
	if reason := tracker_cli_open(&c, ctx.job_root, ctx.command.values[.Tracker_Policy], "", config, a); reason != "" {
		return job_error(reason)
	}
	defer tracker_cli_close(&c)
	store, opened := host.open_store(ctx.job_root, .Write, catalog_directory)
	if opened != .Ok {return job_error(job_status_text(opened))}
	defer host.close_store(&store)
	if status := host.tracker_scope_status(&store, c.scope); status != .Ok {return job_error(job_status_text(status))}
	lease, acquired := tracker_lease_acquire(&store, LEASE_NAME)
	if acquired != .Ok {return job_error(job_status_text(acquired))}
	c.store, c.lease = &store, lease
	service := Spec_Lease{&store, lease.holder, lease.generation, flowrun.darwin_now_ms(nil)}
	flowrun.native_ignore_sigpipe()
	reason := ""
	report: Spec_Report
	report.executed.allocator, report.delivered.allocator = a, a
	if !flowrun.darwin_arm(nil) {
		reason = "cannot install signal handlers"
	} else {
		if _, recovered := host.recover_orphans(&store, ctx.job_root); recovered != .Ok {
			reason = job_status_text(recovered)
		} else if once {
			reason = tracker_serve_pass(ctx, &c, &service, true, &report)
		} else {
			for !flowrun.darwin_signal_requested() {
				runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
				reason = tracker_serve_pass(ctx, &c, &service, false, &report)
				if reason != "" {break}
				flowrun.darwin_wait(nil, 1000)
			}
		}
	}
	was_interrupted := flowrun.darwin_signal_requested()
	released := tracker_lease_release(&store, lease)
	flowrun.darwin_disarm(nil)
	if was_interrupted {
		if once {return job_error("serve interrupted")}
	} else if reason != "" {return job_error(reason)}
	if released != .Ok {return job_error(job_status_text(released))}
	if once {return spec_once_reply(&report, a)}
	return spec_service_reply()
}
