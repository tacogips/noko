package recovery

import rs "../runstate"

WATCH_REPLAY_MAGIC :: u64(0x3257524743523352)
WATCH_REPLAY_BYTES :: 8 * (1 + 64 + 2 + 2 + 19 + 1 + 1 + 5 + 4 + 4)

// Scalars needed to replay one decision at the selected scheduler prefix.
// The selected Workspace supplies the scheduler and active keys separately.
// No worker token, descriptor or caller pointer is encoded.
Watch_Replay_Input :: struct {
	request: Request,
	sample: rs.Sample,
	session: Session,
	teardown: Teardown,
	route: u32,
	retry_delay_ms: u64,
	assembly: rs.Ref,
	parent_input: [32]u8,
	observed: bool,
	observed_ms: u64,
	producer_first, producer_count: u64,
}

@(private)
watch_replay_input_valid :: proc(input: Watch_Replay_Input) -> bool {
	if input.route == 0 || !canonical(input.request) || input.request.op == .Retry ||
	   u8(input.session.state) > u8(Session_State.Ended) ||
	   u8(input.teardown.effects) > u8(Effects_State.Reconciled) {
		return false
	}
	if input.assembly != {} && (input.request.op != .Claim || input.assembly.hash == {} ||
	   u64(input.assembly.size) != input.request.final_bytes) {return false}
	if input.parent_input != {} && input.request.op != .Claim {return false}
	if input.observed {
		if input.request.op != .Progress || input.observed_ms > u64(max(i64)) {return false}
	} else if input.observed_ms != 0 {return false}
	if input.request.op == .Progress {
		if (input.producer_first == 0) != (input.producer_count == 0) ||
		   (input.producer_count != 0 && input.producer_count - 1 > max(u64) - input.producer_first) {return false}
	} else if input.producer_first != 0 || input.producer_count != 0 {return false}
	return (input.session.state == .Live_Conversational) == (input.session.bound != 0)
}

@(private)
c_watch_replay_input :: proc(c: ^Cursor, input: ^Watch_Replay_Input) {
	magic := WATCH_REPLAY_MAGIC
	c_u64(c, &magic)
	if magic != WATCH_REPLAY_MAGIC {c.ok = false; return}
	c_request(c, &input.request)
	c_u64(c, &input.sample.now_ms)
	c_bool(c, &input.sample.cancel)
	c_enum(c, &input.session.state, u8(Session_State.Ended))
	c_u64(c, &input.session.bound)
	c_key(c, &input.teardown.key)
	c_bool(c, &input.teardown.exited)
	c_bool(c, &input.teardown.joined)
	c_bool(c, &input.teardown.retired)
	c_enum(c, &input.teardown.effects, u8(Effects_State.Reconciled))
	c_u32(c, &input.route)
	c_u64(c, &input.retry_delay_ms)
	c_u32(c, &input.assembly.size)
	c_hash(c, &input.assembly.hash)
	c_hash(c, &input.parent_input)
	c_bool(c, &input.observed)
	c_u64(c, &input.observed_ms)
	c_u64(c, &input.producer_first)
	c_u64(c, &input.producer_count)
}

encode_watch_input :: proc(value: Watch_Replay_Input) -> (out: [WATCH_REPLAY_BYTES]u8, ok: bool) {
	if !watch_replay_input_valid(value) {return {}, false}
	input := value
	c := Cursor{buf = out[:], write = true, ok = true}
	c_watch_replay_input(&c, &input)
	if !c.ok || c.pos != len(out) {return {}, false}
	return out, true
}

decode_watch_input :: proc(data: []u8) -> (Watch_Replay_Input, bool) {
	if len(data) != WATCH_REPLAY_BYTES {return {}, false}
	input: Watch_Replay_Input
	c := Cursor{buf = data, ok = true}
	c_watch_replay_input(&c, &input)
	if !c.ok || c.pos != len(data) || !watch_replay_input_valid(input) {return {}, false}
	return input, true
}

// Recompute a decision against a selected prefix. A serialized view never
// supplies scheduler authority and a replayed effect never permits delivery.
replay_watch_input :: proc(e, scratch: ^Engine, head: ^rs.Workspace, input: Watch_Replay_Input) -> Result {
	if e == nil || head == nil || head.header.watch == .Off || head.header != e.header ||
	   !watch_replay_input_valid(input) {
		return {status = .Invalid, reason = .Malformed}
	}
	view := View{
		identity = head.header.identity, head_revision = head.revision,
		sched = &head.scheduler, active = rs.active_view(head), route = input.route,
		session = input.session, teardown = input.teardown, retry_delay_ms = input.retry_delay_ms,
	}
	return prepare(e, scratch, e.revision, &view, input.sample, input.request)
}
