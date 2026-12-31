package x

import "core:mem"
import "core:time"
import auth "../auth"
import sa "../socialauth"
import soc "../soceffects"
import transport "../transport"
import "spec"

Stream_Sink :: proc(user: rawptr, selected: string) -> bool

Stream_Result :: struct {
	count: int,
	reason: soc.Frame_Status,
}

@(private)
Stream_Projection :: struct {
	op: ^Operation,
	user: rawptr,
	emit: Stream_Sink,
	allocator: mem.Allocator,
}

@(private)
stream_frame :: proc(user: rawptr, frame: []u8) -> bool {
	s := cast(^Stream_Projection)user
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, s.allocator, s.allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	allocator := mem.dynamic_arena_allocator(&scratch)
	root, parsed := soc.decode_json(string(frame), soc.json_bounds(1024 * 1024), allocator)
	data, present := member_kind(root, "data", .Object)
	id, has_id := member_kind(data, "id", .String)
	if parsed != .Valid || !present || !has_id || !spec.digits(id.text, 19) || provider_errors(root) {return false}
	includes, _ := soc.json_member(root, "includes")
	out := buffer_start(1024 * 1024, allocator)
	sel := &s.op.command.operands.select_fields
	if !project_item(&out, data, includes, sel.fields[:sel.count], false) {return false}
	return s.emit(s.user, buffer_text(&out))
}

// The sink is foreground and borrows selected frame bytes only for its
// callback. A callback failure stops reads before another frame is emitted.
stream :: proc(environment: ^Environment, command: Command, user: rawptr, emit: Stream_Sink,
               allocator: mem.Allocator) -> (int, Stream_Result) {
	if environment == nil || emit == nil || command.verb != .Read || spec.get(command.id).effect != .Stream {
		return 2, {}
	}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	op: Operation
	defer operation_close(&op)
	bound := init_operation(&op, environment, command, mem.dynamic_arena_allocator(&scratch))
	if bound != .Complete {return exit_code(bound), {reason = .Refused}}
	seconds := param_number(&op.command.operands, "durationSeconds", 30)
	events := int(param_number(&op.command.operands, "maxEvents", 100))
	deadline := time.tick_add(time.tick_now(), time.Duration(seconds) * time.Second)
	ctx := effects_context(&op)
	if time.tick_diff(deadline, ctx.deadline) > 0 {ctx.deadline = deadline}
	if !live(&op) {return 2, {reason = .Refused}}
	status: auth.Status
	op.main_lease, status = sa.lease(environment.account, &op.main)
	if status != .Ok {return 2, {reason = .Refused}}
	row := spec.get(command.id)
	target := buffer_start(soc.MAX_TARGET, op.allocator)
	put(&target, row.path)
	sep := "?"
	query_pair(&target, &sep, "tweet.fields", POST_FIELDS)
	if target.failed {return 1, {reason = .Refused}}
	op.wire = {method = .GET, authority = authority(environment.origin), target = buffer_text(&target),
		limits = transport.default_limits(), streamed = true}
	op.wire.limits.body = 1024 * 1024 * 1024
	op.wire.limits.total = transport.MAX_TOTAL
	s := Stream_Projection{&op, user, emit, allocator}
	count, failures := 0, 0
	opened := false
	reason: soc.Frame_Status = .Unopened
	for count < events && time.tick_diff(time.tick_now(), ctx.deadline) > 0 {
		if !attach_credential(&op, &op.wire) {return 2, {count, .Refused}}
		seal, sealed := soc.wire_digest(&op.wire)
		if !sealed {return 2, {count, .Invalid}}
		op.seal = seal
		n, frame_result := soc.read_frames(&ctx, op.main_access, &op.wire, 1024*1024, events-count,
			&s, stream_frame, allocator)
		count += n
		reason = frame_result
		switch reason {
		case .Ended, .Dropped:
			opened = true
			if n > 0 {failures = 0}
		case .Unopened:
			if !opened {return 1, {count, reason}}
		case .Invalid, .Refused: return 1, {count, reason}
		case .Exhausted: return 0, {count, reason}
		case .Cancelled: break
		}
		if reason == .Cancelled {break}
		failures += 1
		if failures == 5 {return 1, {count, reason}}
		delay := min(time.Second * time.Duration(1 << u32(failures - 1)), 30*time.Second)
		if !soc.wait_live(&ctx, delay) {reason = .Cancelled; break}
	}
	if opened && !transport.cancelled(ctx.cancel) && time.tick_diff(time.tick_now(), deadline) <= 0 &&
	   (reason == .Cancelled || reason == .Ended || reason == .Dropped) {
		return 0, {count, .Ended}
	}
	return 1, {count, reason}
}

stream_duration :: proc(command: Command) -> u32 {
	input := command.operands
	return u32(param_number(&input, "durationSeconds", 30))
}
