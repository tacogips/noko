#+build darwin
#+vet explicit-allocators

package imagenative

import "core:mem"
import "core:strings"
import "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

// The operation owner supplies immutable input, launcher roots and the last
// successful engine current sample. The owner and its callbacks are synchronous.
@(private)
Native_Tool_Executor :: struct {
	input: Tool_Preparation_Input,
	roots: local.Image_Child_Roots,
	engine_clock: u64,
	cancel_data: rawptr,
	cancelled: proc(rawptr) -> bool,
	retention: Native_Tool_Retention,

	prepared: Tool_Preparation,
	request_deadline: u64,
	last_clock: u64,
	records: [96]^Native_Tool_Record,
	count: int,
	pending: ^Native_Tool_Record,
	busy, stopped: bool,
}

// These are bindings to existing authenticated owner operations. The
// dispatch acknowledgement also supplies the independent submission history,
// borrowed until the next owner call. Neither callback issues authority.
@(private)
Native_Tool_Retention :: struct {
	data: rawptr,
	dispatch: proc(rawptr, Engine_Boundary, Engine_Submission_Dispatch) ->
		(Engine_Submission_Dispatch, dd.ID, []dd.ID, Engine_Outcome),
	accepted: proc(rawptr, Engine_Boundary, Approval_Accepted) -> (Approval_Accepted, Engine_Outcome),
}

@(private)
Native_Tool_Record :: struct {
	allocator: mem.Allocator,
	preparation_storage: []u8,
	published: Tool_Preflight,
	published_bytes: [7*(MAX_TOOL_PATH+1)]u8,
	boundary: Engine_Boundary,
	id: dd.ID,
	raw: local.Image_Child_Result,
	execution: Tool_Execution,
	observed: Tool_Observation,
	after: [Tool_Operand_Slot]Tool_Operand_Pin,
	dispatch, acknowledged_dispatch: Engine_Submission_Dispatch,
	acceptance, acknowledged_acceptance: Approval_Accepted,
	hint: dd.ID,
	receipt: Tool_Receipt,
	tool: Tool_Error,
	stop, outcome: Engine_Outcome,
	retired: []dd.ID,
	stdout, stderr: ^[MAX_TOOL_STREAM]u8,
}

@(private)
native_tool_effects_available :: proc(intent: Tool_Intent, retention: Native_Tool_Retention) -> bool {
	// Cut 4 must provide a trusted pre-launch device baseline and containment.
	if intent.mounted || intent.action == .Attach || intent.action == .Detach do return false
	return intent.action != .Submit || (retention.dispatch != nil && retention.accepted != nil)
}

// Only preparation facts cross this boundary. Keep their backing bytes
// separate from the sealed request even if the engine retains its view.
@(private)
native_tool_publish_preflight :: proc(record: ^Native_Tool_Record, facts: Tool_Preflight) -> bool {
	record.published = facts
	p := &record.published
	p.prior_app, p.attachment, p.verified_mount = {}, {}, {}
	fields := [?]^string{&p.tool.path, &p.subject.path, &p.entitlements.path,
		&p.keychain.binding.keychain_path, &p.keychain.binding.selector, &p.keychain.binding.profile,
		&p.keychain.binding.team}
	at := 0
	for field in fields {
		if len(field^) > MAX_TOOL_PATH || len(field^) > len(record.published_bytes)-at do return false
		n := copy(record.published_bytes[at:], field^)
		field^ = string(record.published_bytes[at:at+n])
		at += n
	}
	return true
}

@(private)
native_tool_preflight_callback :: proc(data: rawptr, boundary: Engine_Boundary, request: Engine_Tool_Request) ->
	(Tool_Preflight, Engine_Outcome) {
	o := (^Native_Tool_Executor)(data)
	if o == nil || o.busy || o.stopped || o.pending != nil || o.prepared.active ||
	   o.cancelled == nil || o.count >= len(o.records) || o.input.engine == nil {
		return {}, engine_refuse(.Authority)
	}
	if !native_tool_effects_available(request.intent, o.retention) {
		o.stopped = true
		return {}, engine_refuse(.Unsupported)
	}
	o.busy = true
	defer o.busy = false
	if o.cancelled(o.cancel_data) {
		o.stopped = true
		return {}, engine_refuse(.Cancelled)
	}
	facts, result := prepare_native_tool(&o.prepared, o.input, boundary, request)
	if engine_bad(result) {
		o.stopped = true
		return {}, result
	}
	approved, read := approval_decode(Approval_Request, o.input.request_bytes)
	err := read
	if err == .None && (!approval_request_grant(&approved, dd.digest_bytes(o.input.request_bytes), boundary.grant) ||
	   facts.now < max(o.last_clock, o.engine_clock)) {
		err = .Stale
	}
	for record in o.records[:o.count] {
		if record.id == facts.invocation_id do err = .Identity
	}
	if err != .None {
		o.stopped = true
		return {}, tool_preflight_release(&o.prepared, engine_refuse(err))
	}

	allocator := o.prepared.allocator
	record, allocated := new(Native_Tool_Record, allocator)
	if allocated != .None {
		o.stopped = true
		return {}, tool_preflight_release(&o.prepared, engine_refuse(.Allocation))
	}
	record.allocator, record.boundary, record.id = allocator, boundary, facts.invocation_id
	o.records[o.count] = record
	o.count += 1
	if !native_tool_publish_preflight(record, facts) {
		o.stopped = true
		return {}, tool_preflight_release(&o.prepared, engine_refuse(.Bounds))
	}
	o.pending, o.request_deadline, o.last_clock = record, approved.overall_deadline, facts.now
	return record.published, engine_ok()
}

// After engine return, release every retained record and any abandoned
// preparation. Root handles remain with the enclosing operation owner.
@(private)
destroy_native_tool_executor :: proc(o: ^Native_Tool_Executor) -> dd.Error {
	if o == nil do return .None
	if o.busy do return .Busy
	err := destroy_tool_preparation(&o.prepared)
	for record in o.records[:o.count] {
		a := record.allocator
		if record.stdout != nil && mem.free_with_size(record.stdout, MAX_TOOL_STREAM, a) != .None do err = .IO
		if record.stderr != nil && mem.free_with_size(record.stderr, MAX_TOOL_STREAM, a) != .None do err = .IO
		if record.retired != nil && delete(record.retired, a) != .None do err = .IO
		if record.preparation_storage != nil && delete(record.preparation_storage, a) != .None do err = .IO
		if mem.free_with_size(record, size_of(Native_Tool_Record), a) != .None do err = .IO
	}
	o^ = {}
	return err
}

@(private)
native_tool_close_prepared :: proc(o: ^Native_Tool_Executor, record: ^Native_Tool_Record) -> dd.Error {
	// Move the backing allocation out, but close all the preparation's FDs.
	// The private record and any returned observations still borrow its paths.
	record.preparation_storage, o.prepared.storage = o.prepared.storage, nil
	return destroy_tool_preparation(&o.prepared)
}

// Equality covers unused inline slots, too. Validate storage lengths before
// invoking the accessor that resolves the derived target and requirement.
@(private)
native_tool_invocation_equal :: proc(actual, expected: ^Tool_Invocation) -> bool {
	if actual == nil || expected == nil || actual.word_count < 2 || actual.word_count > MAX_TOOL_WORDS ||
	   actual.requirement_len < 0 || actual.requirement_len > len(actual.requirement) ||
	   (actual.requirement_len != 0 && actual.word_count <= 5) ||
	   actual.target_len < 0 || actual.target_len > len(actual.target_storage) ||
	   actual.tool <= .Invalid || actual.tool > .Hdiutil ||
	   actual.intent.action <= .Invalid || actual.intent.action > .Detach ||
	   actual.intent.target <= .Invalid || actual.intent.target > .DMG ||
	   actual.authority.scope <= .Invalid || actual.authority.scope > .Copy ||
	   actual^ != expected^ {
		return false
	}
	a, ac := tool_argv(actual)
	b, bc := tool_argv(expected)
	if ac != bc || ac != actual.word_count || a != b || a[0] != expected.executable.path do return false
	for word in a[:ac] {
		if len(word) == 0 || len(word) > MAX_TOOL_PATH || strings.index_byte(word, 0) >= 0 do return false
	}
	return true
}

@(private)
native_tool_dd_error :: proc(err: Tool_Error) -> dd.Error {
	switch err {
	case .Invalid: return .Invalid
	case .None: return .None
	case .Policy, .Authority: return .Authority
	case .Identity, .Recycled: return .Identity
	case .Bounds: return .Bounds
	case .Malformed: return .Record
	case .Failed, .Rejected: return .IO
	case .Cancelled: return .Cancelled
	case .Timeout: return .Timeout
	case .Recovery_Required: return .Recovery_Required
	}
	return .Invalid
}

@(private)
native_tool_execute_callback :: proc(data: rawptr, boundary: Engine_Boundary, invocation: ^Tool_Invocation) ->
	(Tool_Execution, Tool_Observation, Engine_Outcome) {
	return native_tool_execute((^Native_Tool_Executor)(data), boundary, invocation, local.run_image_child, recheck_native_tool)
}

// The enclosing operation still owns scratch, moves, platform containment and
// lease teardown. This closes any abandoned preparation and preserves the
// execution record for reconciliation.
@(private)
native_tool_abandon_preparation :: proc(o: ^Native_Tool_Executor) -> dd.Error {
	if o == nil do return .Invalid
	if o.busy do return .Busy
	o.stopped = true
	o.pending = nil
	return destroy_tool_preparation(&o.prepared)
}

@(private)
Native_Tool_Child :: #type proc(local.Image_Child_Request, local.Image_Child_Checks,
	^[MAX_TOOL_STREAM]u8, ^[MAX_TOOL_STREAM]u8) -> local.Image_Child_Result

@(private)
Native_Tool_Recheck :: #type proc(^Tool_Preparation, Engine_Boundary, bool) ->
	(Named_Pin, Keychain_Observation, Engine_Outcome)

@(private)
Native_Tool_Call :: struct {
	owner: ^Native_Tool_Executor,
	record: ^Native_Tool_Record,
	invocation: ^Tool_Invocation,
	recheck: Native_Tool_Recheck,
	launch: local.Image_Child_Request,
	last_host: u64,
	stop: Engine_Outcome,
	final_checked: bool,
}

@(private)
native_tool_sample :: proc(c: ^Native_Tool_Call) -> dd.Error {
	o := c.owner
	if o.cancelled(o.cancel_data) do return .Cancelled
	now := tool_preflight_clock(4)
	if now == 0 || now < max(o.last_clock, o.engine_clock) do return .Stale
	o.last_clock = now
	if now >= min(o.prepared.expected.deadline, o.request_deadline) do return .Timeout
	return .None
}

@(private)
native_tool_cancelled :: proc(data: rawptr) -> bool {
	c := (^Native_Tool_Call)(data)
	return c.owner.cancelled(c.owner.cancel_data)
}

@(private)
native_tool_live :: proc(c: ^Native_Tool_Call, post: bool) -> Engine_Outcome {
	if engine_bad(c.stop) do return c.stop
	if err := native_tool_sample(c); err != .None do return engine_refuse(err)
	p := &c.owner.prepared
	f, observed := tool_host_current(p, p.boundary, c.last_host, min(p.expected.deadline, c.owner.request_deadline), post)
	if engine_bad(observed) do return observed
	c.last_host = f.now
	if !tool_operand_host_matches(p, f, post) do return engine_refuse(.Stale)
	if err := native_tool_sample(c); err != .None do return engine_refuse(err)
	return engine_ok()
}

@(private)
native_tool_child_current :: proc(data: rawptr, now: u64) -> dd.Error {
	c := (^Native_Tool_Call)(data)
	if !engine_bad(c.stop) {
		// The runner sampled the clock first. This guard prevents a stale
		// drain sample from reopening authority after a later local sample.
		if now == 0 || now < c.owner.last_clock {
			c.stop = engine_refuse(.Stale)
		} else {
			c.owner.last_clock = now
			c.stop = native_tool_live(c, false)
		}
	}
	return engine_normalize(c.stop).primary
}

@(private)
native_tool_recheck :: proc(c: ^Native_Tool_Call, post: bool) ->
	(Named_Pin, Keychain_Observation, Engine_Outcome) {
	if current := native_tool_live(c, post); engine_bad(current) do return {}, {}, current
	p := &c.owner.prepared
	pin, keychain, outcome := c.recheck(p, p.boundary, post)
	if engine_bad(outcome) do return pin, keychain, outcome
	return pin, keychain, native_tool_live(c, post)
}

@(private)
native_tool_child_final :: proc(data: rawptr, submitted: local.Image_Child_Request) -> dd.Error {
	c := (^Native_Tool_Call)(data)
	if engine_bad(c.stop) do return engine_normalize(c.stop).primary
	want := c.launch
	words := submitted.words
	if c.final_checked || submitted.tool != want.tool || submitted.action != want.action ||
	   submitted.executable != want.executable || submitted.pin != want.pin ||
	   submitted.developer_root != want.developer_root || submitted.cwd != want.cwd ||
	   submitted.roots != want.roots || submitted.start_after != want.start_after ||
	   submitted.engine_clock != want.engine_clock || submitted.deadline != want.deadline ||
	   submitted.request_deadline != want.request_deadline || len(words) != len(want.words) ||
	   !native_tool_invocation_equal(c.invocation, &c.owner.prepared.expected) {
		c.stop = engine_refuse(.Identity)
		return .Identity
	}
	sealed, count := tool_argv(&c.owner.prepared.expected)
	if len(words) != count {
		c.stop = engine_refuse(.Identity)
		return .Identity
	}
	for word, i in words {
		if word != sealed[i] {
			c.stop = engine_refuse(.Identity)
			return .Identity
		}
	}
	pin, keychain, current := native_tool_recheck(c, false)
	c.stop = current
	if engine_bad(current) do return engine_normalize(current).primary
	c.record.execution.tool_before, c.record.execution.keychain_before = pin, keychain
	c.final_checked = true
	return .None
}

@(private)
native_tool_dispatch :: proc(c: ^Native_Tool_Call) -> Engine_Outcome {
	o, r := c.owner, c.record
	p := &o.prepared
	slot := Tool_Operand_Slot.ZIP if p.intent.target == .App else Tool_Operand_Slot.DMG
	file := p.operands.nodes[slot].pin.file.content
	subject := tool_operand_named_pin(&p.operands.nodes[slot])
	if subject != p.expected.subject || file.length == 0 || file.digest != subject.digest do return engine_refuse(.Pin)
	r.observed.submission.before = subject
	r.dispatch = {p.expected.id, .App_Zip if slot == .ZIP else .DMG, {file.length, file.digest}}
	if current := native_tool_live(c, false); engine_bad(current) do return current
	ack, known, retired, outcome := o.retention.dispatch(o.retention.data, p.boundary, r.dispatch)
	r.acknowledged_dispatch = ack
	if engine_bad(outcome) do return outcome
	if ack != r.dispatch do return {.Unknown, .Identity, .None}
	if len(retired) > IMAGE_APPROVAL_PAYLOAD_MAX / size_of(dd.ID) do return engine_refuse(.Bounds)
	if len(retired) != 0 {
		ids, allocated := make([]dd.ID, len(retired), r.allocator)
		if allocated != .None do return engine_refuse(.Allocation)
		copy(ids, retired)
		r.retired = ids
		r.observed.submission.retired_ids = ids
	}
	r.observed.submission.expected_id = known
	return native_tool_live(c, false)
}

@(private)
native_tool_stream :: proc(f: local.Image_Child_Stream, bytes: ^[MAX_TOOL_STREAM]u8) -> []u8 {
	if bytes == nil || f.count < 0 || f.count > len(bytes) || !f.eof || f.overflow || f.discarded != 0 do return nil
	return bytes[:f.count]
}

@(private)
native_tool_child_facts :: proc(r: ^Native_Tool_Record, final_checked: bool) -> dd.Error {
	raw, e := r.raw, &r.execution
	e.started, e.finished, e.reaped = raw.started, raw.finished, raw.exact_reap
	e.stdout_overflow, e.stderr_overflow = raw.stdout.overflow, raw.stderr.overflow
	e.stdout, e.stderr = native_tool_stream(raw.stdout, r.stdout), native_tool_stream(raw.stderr, r.stderr)
	e.exact_launch = final_checked && raw.exact_launch && raw.spawn_attempted && raw.launched && !raw.no_spawn
	e.cleanup_clean = raw.cleanup == .None
	if raw.no_spawn && !raw.launched && !raw.exact_reap && !raw.lost_custody && raw.started == 0 {
		e.state = .Not_Started if e.cleanup_clean else .Unknown
		return raw.cleanup
	}
	e.state = .Unknown
	e.cleanup_clean = e.cleanup_clean && raw.exact_reap && raw.group_absent && !raw.lost_custody
	if raw.exact_reap {
		exited, signalled := posix.WIFEXITED(raw.status), posix.WIFSIGNALED(raw.status)
		if exited do e.exit_code = int(posix.WEXITSTATUS(raw.status))
		if (exited || signalled) && !raw.lost_custody && raw.launched && !raw.no_spawn {
			#partial switch raw.primary {
			case .Cancelled: e.state = .Cancelled
			case .Timeout: e.state = .Timed_Out
			case: e.state = .Exited if exited else .Signalled
			}
		}
	}
	if raw.cleanup != .None do return raw.cleanup
	if !e.cleanup_clean || e.state == .Unknown do return .Recovery_Required
	return .None
}

@(private)
native_tool_postflight :: proc(c: ^Native_Tool_Call) -> Engine_Outcome {
	r, p := c.record, &c.owner.prepared
	r.execution.authority_current, r.execution.operands_held = false, false
	pin, key, outcome := native_tool_recheck(c, true)
	if engine_bad(outcome) do return outcome
	if p.intent.action == .Submit {
		slot := Tool_Operand_Slot.ZIP if p.intent.target == .App else Tool_Operand_Slot.DMG
		after := p.after[slot]
		subject := Named_Pin{p.expected.subject.path, after.stat.id, after.file.content.digest}
		if subject != p.expected.subject || after.file.content.length != r.dispatch.input.length {
			return engine_refuse(.Stale)
		}
		r.observed.submission.after = subject
	}
	r.after = p.after
	r.execution.tool_after, r.execution.keychain_after = pin, key
	r.execution.authority_current, r.execution.operands_held = true, true
	return engine_ok()
}

@(private)
native_tool_run :: proc(c: ^Native_Tool_Call, child: Native_Tool_Child) -> Engine_Outcome {
	o, r := c.owner, c.record
	p := &o.prepared
	if !native_tool_effects_available(p.intent, o.retention) do return engine_refuse(.Unsupported)
	if o.cancelled == nil || child == nil || c.recheck == nil || o.engine_clock < p.facts.now ||
	   o.request_deadline < p.authority.deadline {
		return engine_refuse(.Authority)
	}
	if o.engine_clock >= p.expected.deadline do return engine_refuse(.Timeout)
	if !tool_boundary_matches(p.boundary, p.intent) do return engine_refuse(.Authority)
	expected, built := build_tool(&p.policy, p.authority, p.paths, p.intent, p.facts)
	if built != .None do return engine_refuse(native_tool_dd_error(built))
	if !native_tool_invocation_equal(&p.expected, &expected) ||
	   !native_tool_invocation_equal(c.invocation, &expected) {
		return engine_refuse(.Identity)
	}
	if p.executable.count < 1 || p.executable.count > len(p.executable.fd) ||
	   !p.operands.nodes[.Work].open {
		return engine_refuse(.Identity)
	}

	c.last_host = max(p.facts.now, o.engine_clock)
	_, _, rechecked := native_tool_recheck(c, false)
	if engine_bad(rechecked) do return rechecked
	out, allocated := new([MAX_TOOL_STREAM]u8, r.allocator)
	if allocated != .None do return engine_refuse(.Allocation)
	r.stdout = out
	err, allocated_err := new([MAX_TOOL_STREAM]u8, r.allocator)
	if allocated_err != .None do return engine_refuse(.Allocation)
	r.stderr = err
	if p.intent.action == .Submit {
		if dispatch := native_tool_dispatch(c); engine_bad(dispatch) do return dispatch
	}

	resolved, count := tool_argv(&p.expected)
	backing: [MAX_TOOL_WORDS][MAX_TOOL_PATH]u8
	words: [MAX_TOOL_WORDS]string
	for word, i in resolved[:count] {
		n := copy(backing[i][:], word)
		words[i] = string(backing[i][:n])
	}
	work := p.operands.nodes[.Work]
	c.launch = {
		tool = local.Image_Child_Tool(p.expected.tool), action = local.Image_Child_Action(p.intent.action),
		executable = p.executable.fd[p.executable.count-1],
		pin = {p.expected.executable.path, p.expected.executable.id, p.expected.executable.digest},
		developer_root = p.policy.developer_root, words = words[:count],
		cwd = {work.fd, work.path, work.pin.stat.id}, roots = o.roots,
		start_after = p.expected.start_after, engine_clock = o.engine_clock,
		deadline = p.expected.deadline, request_deadline = o.request_deadline,
	}
	defer c.launch = {}
	if current := native_tool_live(c, false); engine_bad(current) do return current
	r.raw = child(c.launch, {c, native_tool_cancelled, native_tool_child_current, native_tool_child_final}, r.stdout, r.stderr)
	c.launch.words = nil
	cleanup := native_tool_child_facts(r, c.final_checked)
	e, raw := &r.execution, r.raw
	if p.intent.action == .Submit && e.state != .Not_Started {
		if reply, parsed := parse_notary_reply(e.stdout); parsed == .None do r.hint = reply.id
	}
	// These classifications have their own raw evidence. Retain them even
	// if another failure requires bypassing the engine interpreter.
	if raw.primary == .Bounds && (e.stdout_overflow || e.stderr_overflow) do r.tool = .Bounds
	if e.state == .Cancelled do r.tool = .Cancelled
	if e.state == .Timed_Out do r.tool = .Timeout
	primary := raw.primary
	if primary == .None && engine_bad(c.stop) do primary = engine_normalize(c.stop).primary
	if cleanup == .None do cleanup = c.stop.cleanup
	if raw.lost_custody && primary == .None do primary = .Recovery_Required
	terminal_failure := e.state == .Signalled || (e.state == .Exited && e.exit_code != 0)
	if terminal_failure && primary == .None {
		primary, r.tool = .IO, .Failed
	} else if e.state == .Exited && e.exit_code > 0 && raw.primary == .IO &&
		raw.cleanup != .None && r.tool == .Invalid {
		// Exact wait evidence remains available when transport teardown fails.
		r.tool = .Failed
	}
	if !native_tool_invocation_equal(c.invocation, &p.expected) {
		if primary == .None do primary = .Identity
		if e.state != .Not_Started do e.state = .Unknown
	}
	if e.state == .Not_Started {
		if primary == .None do primary = .IO
		if cleanup != .None do return {.Unknown, primary, cleanup}
		return engine_refuse(primary)
	}
	if cleanup != .None {
		return {.Unknown, .IO if primary == .None else primary, cleanup}
	}
	if e.state == .Unknown || !e.exact_launch {
		return {.Unknown, .Identity if primary == .None else primary, .None}
	}
	// Only a complete, undiscarded transport may enter forward postflight.
	// Stopped children retain their transport evidence for reconciliation.
	if raw.primary != .None || engine_bad(c.stop) {
		checked := check_tool_execution(&p.expected, e^)
		#partial switch checked {
		case .Timeout, .Cancelled, .Bounds, .Authority, .Identity:
			if native_tool_dd_error(checked) == primary {
				r.tool = checked
				// The engine fences a started Submit whose receipt is missing.
				// Other interrupted mutations still need reconciliation.
				if !production_only(p.intent.action) || p.intent.action == .Submit do return engine_ok()
			}
		case:
		}
		return {.Unknown, .IO if primary == .None else primary, .None}
	}
	if raw.stdout.count < 0 || raw.stderr.count < 0 ||
	   e.stdout_overflow || e.stderr_overflow ||
	   raw.stdout.count > MAX_TOOL_STREAM || raw.stderr.count > MAX_TOOL_STREAM {
		return {.Unknown, .Bounds if primary == .None else primary, .None}
	}
	if !raw.stdout.eof || !raw.stderr.eof || raw.stdout.discarded != 0 || raw.stderr.discarded != 0 {
		return {.Unknown, .IO, .Recovery_Required}
	}
	if e.started < max(p.expected.start_after, o.engine_clock) || e.finished < e.started ||
	   e.finished > tool_preflight_clock(4) {
		return {.Unknown, .Identity if primary == .None else primary, .None}
	}
	if e.finished >= min(p.expected.deadline, o.request_deadline) {
		return {.Unknown, .Timeout if primary == .None else primary, .None}
	}
	if primary == .IO {
		// A failed child can leave an unchanged tree. Prove that case
		// without requiring or promoting the successful mutation shape.
		pin, keychain, unchanged := native_tool_recheck(c, false)
		if engine_bad(unchanged) do return {.Unknown, primary, unchanged.cleanup}
		e.tool_after, e.keychain_after = pin, keychain
		e.authority_current, e.operands_held = true, true
		if !native_tool_invocation_equal(c.invocation, &p.expected) {
			e.state = .Unknown
			return {.Unknown, primary, .None}
		}
		return engine_ok()
	}
	if post := native_tool_postflight(c); engine_bad(post) {
		return {.Unknown, post.primary if primary == .None else primary, post.cleanup}
	}
	if !native_tool_invocation_equal(c.invocation, &p.expected) {
		e.state = .Unknown
		return {.Unknown, .Identity if primary == .None else primary, .None}
	}
	receipt, parsed := interpret_tool_result(&p.expected, e^, r.observed)
	r.tool = parsed
	if parsed != .None do return engine_ok()
	r.receipt = receipt
	if p.intent.action != .Submit do return engine_ok()

	// This interpretation is provisional until the checked descriptor close.
	// An uncertain Accepted acknowledgement keeps the dispatch and parsed ID.
	if current := native_tool_live(c, true); engine_bad(current) do return {.Unknown, current.primary, current.cleanup}
	if !native_tool_invocation_equal(c.invocation, &p.expected) {
		e.state = .Unknown
		return {.Unknown, .Identity, .None}
	}
	r.acceptance = {r.dispatch, receipt.submission.reply.id}
	ack, accepted := o.retention.accepted(o.retention.data, p.boundary, r.acceptance)
	r.acknowledged_acceptance = ack
	if engine_bad(accepted) do return {.Unknown, accepted.primary, accepted.cleanup}
	if ack != r.acceptance do return {.Unknown, .Identity, .None}
	if post := native_tool_postflight(c); engine_bad(post) do return {.Unknown, post.primary, post.cleanup}
	if !native_tool_invocation_equal(c.invocation, &p.expected) {
		e.state = .Unknown
		return {.Unknown, .Identity, .None}
	}
	return engine_ok()
}

@(private)
native_tool_execute :: proc(o: ^Native_Tool_Executor, boundary: Engine_Boundary,
	invocation: ^Tool_Invocation, child: Native_Tool_Child, recheck: Native_Tool_Recheck) -> (Tool_Execution, Tool_Observation, Engine_Outcome) {
	if o == nil || o.busy || o.pending == nil || !o.prepared.active {
		return {}, {}, engine_refuse(.Authority)
	}
	o.busy = true
	defer o.busy = false
	r := o.pending
	o.pending = nil
	p := &o.prepared
	expected := p.expected
	e := &r.execution
	e^ = {
		attempt = expected.authority.attempt, invocation = expected.id,
		request_digest = expected.authority.request_digest, scope = expected.authority.scope, intent = expected.intent,
		exit_code = -1, state = .Not_Started, cleanup_clean = true,
	}
	call := Native_Tool_Call{owner = o, record = r, invocation = invocation, recheck = recheck, stop = engine_ok()}
	result := engine_refuse(.Authority)
	deadline := min(expected.deadline, o.request_deadline)
	if !o.stopped && boundary == p.boundary {
		result = native_tool_run(&call, child)
	}
	if result.cleanup == .None && !e.cleanup_clean do result.cleanup = .Recovery_Required
	if closed := native_tool_close_prepared(o, r); closed != .None && result.cleanup == .None do result.cleanup = closed
	if result.cleanup != .None {
		e.cleanup_clean = false
		if e.state == .Not_Started do e.state = .Unknown
		primary := result.primary
		if primary == .None do primary = native_tool_dd_error(r.tool) if r.tool != .Invalid else .IO
		result = {.Unknown, .IO if primary == .None else primary, result.cleanup}
	}
	if !engine_bad(result) && r.tool == .None {
		// Close may have consumed the last of the budget. No new owner
		// request or forward effect may follow a local stop observation.
		err := dd.Error.None
		if o.cancelled(o.cancel_data) {
			err = .Cancelled
		} else {
			now := tool_preflight_clock(4)
			if now == 0 || now < o.last_clock {
				err = .Stale
			} else if now >= deadline {
				err = .Timeout
			} else {
				o.last_clock = now
			}
		}
		if err != .None do result = {.Unknown, err, .None}
	}
	o.stopped = engine_bad(result) || r.tool != .None
	r.stop, r.outcome = call.stop, result
	observed := Tool_Observation{}
	if !engine_bad(result) do observed = r.observed
	return e^, observed, result
}
