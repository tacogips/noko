package x

import "core:mem"
import "core:time"
import "core:sys/posix"
import store "../intentstore"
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
	invalid_frame: bool,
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
	if parsed != .Valid || !present || !has_id || !spec.digits(id.text, 19) || provider_errors(root) {
		s.invalid_frame = true
		return false
	}
	includes, _ := soc.json_member(root, "includes")
	out := buffer_start(1024 * 1024, allocator)
	sel := &s.op.command.operands.select_fields
	if !project_item(&out, data, includes, sel.fields[:sel.count], false) {
		s.invalid_frame = true
		return false
	}
	return s.emit(s.user, buffer_text(&out))
}

@(private)
Reader_Stream_Retry :: struct {
	opened: bool,
	failures: int,
}

@(private)
reader_stream_retry :: proc(retry: ^Reader_Stream_Retry, reason: soc.Frame_Status) -> (time.Duration, bool) {
	switch reason {
	case .Ended, .Dropped:
		retry.opened = true
		retry.failures = 0
	case .Unopened:
		if !retry.opened {return {}, false}
		retry.failures += 1
		if retry.failures >= 5 {return {}, false}
	case .Invalid, .Refused, .Cancelled, .Exhausted:
		return {}, false
	}
	return min(time.Duration(1 << u32(retry.failures)) * time.Second, 30*time.Second), true
}

// Frames are borrowed for the sink call only. A false result stops the
// foreground reader before another frame or connection.
stream :: proc(environment: ^Environment, command: Command, user: rawptr, emit: Stream_Sink,
               allocator: mem.Allocator) -> (int, Stream_Result) {
	return reader_stream_run(environment, command, {user, emit}, {}, allocator)
}

// The saved host must authenticate the launch and its exact private sink
// through effects.authorize. The start fence is written before leasing and a
// second execution of this launch performs zero reads. Resume is host-owned.
reader_stream_saved :: proc(environment: ^Environment, command: Command, launch: soc.Digest,
                            allocator: mem.Allocator) -> (int, Stream_Result) {
	if environment == nil || environment.invocation == nil || launch == {} ||
	   command.primary != spec.operation_right(command.id) {
		return 2, {reason = .Refused}
	}
	inv := environment.invocation
	if inv.sink.emit == nil || inv.related != nil || inv.local != nil ||
	   inv.files.read != nil || inv.files.create != nil || inv.files.roots != nil ||
	   inv.plan.previous != {} || inv.plan.prior_state != {} || inv.plan.files != nil ||
	   inv.deadline == {} || environment.effects.authorize == nil {
		return 2, {reason = .Refused}
	}
	bounded := environment^
	bounded.invocation = nil
	if time.tick_diff(bounded.effects.deadline, inv.deadline) < 0 {bounded.effects.deadline = inv.deadline}
	return reader_stream_run(&bounded, command, inv.sink, launch, allocator)
}

@(private)
Reader_Saved_Stream :: struct {
	host: soc.Context,
	launch: soc.Digest,
}

@(private)
reader_saved_stream_live :: proc(user: rawptr) -> bool {
	s := cast(^Reader_Saved_Stream)user
	return s.host.live != nil && s.host.live(s.host.user)
}

@(private)
reader_saved_stream_authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
	s := cast(^Reader_Saved_Stream)user
	request := request
	request.launch = s.launch
	return s.host.authorize(s.host.user, request)
}

@(private)
reader_saved_stream_wall :: proc(user: rawptr) -> i64 {
	s := cast(^Reader_Saved_Stream)user
	return s.host.wall_seconds(s.host.user) if s.host.wall_seconds != nil else 0
}

@(private)
reader_saved_stream_fault :: proc(user: rawptr, point: soc.Fault, ordinal: u32) -> bool {
	s := cast(^Reader_Saved_Stream)user
	return s.host.fault(s.host.user, point, ordinal) if s.host.fault != nil else true
}

@(private)
reader_stream_fence :: proc(dir: posix.FD, launch: soc.Digest) -> bool {
	if !store.private_directory(dir) {return false}
	leaf: [len("x-stream-")+64+1]u8
	copy(leaf[:], "x-stream-")
	hex: [64]u8
	digest_hex(launch, &hex)
	copy(leaf[len("x-stream-"):], hex[:])
	record := launch
	return store.create_once(dir, cstring(&leaf[0]), record[:]) == .Durable
}

@(private)
reader_stream_run :: proc(environment: ^Environment, command: Command, sink: Invocation_Sink,
                          launch: soc.Digest, allocator: mem.Allocator) -> (int, Stream_Result) {
	if environment == nil || sink.emit == nil || command.verb != .Read || spec.get(command.id).effect != .Stream {
		return 2, {reason = .Invalid}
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
	bounded := environment^
	saved := Reader_Saved_Stream{environment.effects, launch}
	if launch != {} {
		bounded.effects.user = &saved
		bounded.effects.live = reader_saved_stream_live
		bounded.effects.authorize = reader_saved_stream_authorize
		bounded.effects.wall_seconds = reader_saved_stream_wall
		bounded.effects.fault = reader_saved_stream_fault
	}
	op.env = &bounded
	ctx := effects_context(&op)
	if time.tick_diff(deadline, ctx.deadline) > 0 {ctx.deadline = deadline}
	if !live(&op) || transport.cancelled(ctx.cancel) || time.tick_diff(time.tick_now(), ctx.deadline) <= 0 ||
	   !authorize(&op, {point = .Read, access = op.main_access}) {return 2, {reason = .Refused}}
	if launch != {} && !reader_stream_fence(ctx.dir, launch) {return 1, {reason = .Refused}}
	if !reader_take_lease(&op) {return 2, {reason = .Refused}}
	row := spec.get(command.id)
	target := buffer_start(soc.MAX_TARGET, op.allocator)
	put(&target, row.path)
	sep := "?"
	query_pair(&target, &sep, "tweet.fields", POST_FIELDS)
	if target.failed {return 1, {reason = .Refused}}
	op.wire = {method = .GET, authority = authority(environment.origin), target = buffer_text(&target),
		limits = transport.default_limits(), streamed = true}
	op.wire.limits.head = 30*time.Second
	op.wire.limits.error_body = 16*1024
	op.wire.limits.total = transport.MAX_TOTAL
	s := Stream_Projection{op = &op, user = sink.user, emit = sink.emit, allocator = allocator}
	count := 0
	retry: Reader_Stream_Retry
	reason: soc.Frame_Status = .Unopened
	requests := op.main.need.limits.requests
	remaining := op.main.need.limits.response_bytes
	for count < events && requests > 0 && remaining > 0 && time.tick_diff(time.tick_now(), ctx.deadline) > 0 {
		// read_frames returns no byte count. Reserve before dialing so even
		// keepalives and a disconnected tail cannot exceed the total grant.
		op.wire.limits.body = min(remaining, u64(16*1024*1024))
		requests -= 1
		remaining -= op.wire.limits.body
		if !attach_credential(&op, &op.wire) {return 2, {count, .Refused}}
		seal, sealed := soc.wire_digest(&op.wire)
		if !sealed {return 2, {count, .Invalid}}
		op.seal = seal
		n, frame_result := soc.read_frames(&ctx, op.main_access, &op.wire, 1024*1024, events-count,
			&s, stream_frame, allocator)
		count += n
		reason = .Invalid if s.invalid_frame else frame_result
		if reason == .Exhausted {return 0, {count, reason}}
		delay, again := reader_stream_retry(&retry, reason)
		if !again {break}
		if requests == 0 || remaining == 0 {return 1, {count, .Refused}}
		if !soc.wait_live(&ctx, delay) {reason = .Cancelled; break}
	}
	if (retry.opened || count > 0) && !transport.cancelled(ctx.cancel) && live(&op) &&
	   time.tick_diff(time.tick_now(), deadline) <= 0 &&
	   (reason == .Cancelled || reason == .Ended || reason == .Dropped) {
		return 0, {count, .Ended}
	}
	return 1, {count, reason}
}

stream_duration :: proc(command: Command) -> u32 {
	input := command.operands
	return u32(param_number(&input, "durationSeconds", 30))
}
