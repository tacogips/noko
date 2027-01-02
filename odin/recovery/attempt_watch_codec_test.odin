#+test
package recovery

import "core:testing"
import fr "../flowrun"
import rs "../runstate"

@(test)
attempt_watch_engine_image_requires_selected_mode :: proc(t: ^testing.T) {
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}},
	               limit = 12, start_ms = 1000, deadline_ms = 300000,
	               monitored = true, watch = .Window, stall_ms = 180000}
	key := rs.Key{identity = h.identity, ticket = {run_id = 7, serial = 1}, attempt = 1}
	p, status := resolve_policy({})
	if !testing.expect(t, status == .Ok) {return}
	eng: Engine
	if !testing.expect(t, init(&eng, h, p, key, 2, h.start_ms) == .Ok) {return}
	image: [IMAGE_MAX]u8
	n, digest, ok := export(&eng, image[:])
	if !testing.expect(t, ok) {return}
	want := Restore_Expect{identity = h.identity, head_revision = 2, commitment = digest}
	dst, scratch: Engine
	testing.expect(t, restore_watch(&dst, &scratch, image[:n], want, h, p) == .Ok)
	testing.expect(t, dst.header == h && dst.policy == p)
	testing.expect(t, restore(&dst, &scratch, image[:n], want) == .Wrong_Identity)
	other := h
	other.watch = .Normal
	testing.expect(t, restore_watch(&dst, &scratch, image[:n], want, other, p) == .Wrong_Identity)
	other = h
	other.limit += 1
	testing.expect(t, restore_watch(&dst, &scratch, image[:n], want, other, p) == .Wrong_Identity)
	wrong := p
	wrong.max_replacements += 1
	testing.expect(t, restore_watch(&dst, &scratch, image[:n], want, h, wrong) == .Wrong_Identity)
	testing.expect(t, dst.header == h && dst.policy == p)
}

@(test)
attempt_watch_replay_input_round_trips_scalars :: proc(t: ^testing.T) {
	key := rs.Key{identity = {run_id = 7}, ticket = {run_id = 7, serial = 2}, attempt = 4}
	input := Watch_Replay_Input{
		request = {id = 8, key = key, op = .Progress, seq = 2, progress = .Output},
		sample = {now_ms = 1200},
		session = {state = .Live_Conversational, bound = 9},
		teardown = {key = key, exited = true, joined = true, retired = true, effects = .None_Outstanding},
		route = 2,
	}
	encoded, ok := encode_watch_input(input)
	if !testing.expect(t, ok) {return}
	decoded, read := decode_watch_input(encoded[:])
	testing.expect(t, read && decoded == input)
	_, read = decode_watch_input(encoded[:len(encoded)-1])
	testing.expect(t, !read)
	input.session.state = .Ended
	_, ok = encode_watch_input(input)
	testing.expect(t, !ok)
}

@(test)
attempt_watch_replay_binds_to_the_selected_scheduler :: proc(t: ^testing.T) {
	source :: `{"format":"noko-local-v1","id":"watch","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"worker","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"worker"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`
	plan, code := fr.plan_compile(transmute([]u8)string(source), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fr.plan_release(&plan)
	current, a_err := new(rs.Workspace)
	if !testing.expect(t, a_err == nil) {return}
	defer free(current)
	reserved, b_err := new(rs.Workspace)
	if !testing.expect(t, b_err == nil) {return}
	defer free(reserved)
	h := rs.Header{
		identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}},
		limit = 12, start_ms = 1000, deadline_ms = 300000,
		monitored = true, watch = .Normal, stall_ms = 180000,
	}
	if !testing.expect(t, rs.create(current, plan, h)) {return}
	sample := rs.Sample{now_ms = h.start_ms + 1}
	r := rs.prepare(current, plan, h.identity, current.revision, sample, {event = {op = .Reserve}}, reserved)
	if !testing.expect(t, r.status == .Prepared && r.record.issued_count == 1) {return}
	seed := r.record.issued[0]
	commands := [?]rs.Command{
		{event = {op = .Dispatch, key = seed}},
		{event = {op = .Complete, key = seed, outcome = .Success}},
		{event = {op = .Reserve}},
	}
	for command in commands {
		current, reserved = reserved, current
		sample.now_ms += 1
		r = rs.prepare(current, plan, h.identity, current.revision, sample, command, reserved)
		if !testing.expect(t, r.status == .Prepared) {return}
	}
	if !testing.expect(t, r.record.issued_count == 1) {return}
	key := r.record.issued[0]
	engine, scratch: Engine
	policy, status := resolve_policy({})
	if !testing.expect(t, status == .Ok && init(&engine, h, policy, key, reserved.revision, sample.now_ms) == .Ok) {return}
	request := Request{id = 1, op = .Claim, key = key, input_rev = 8, final_bytes = 12,
	                   auth = {request = 1, key = key, input_rev = 8, route = 2, revision = reserved.revision,
	                           grant_ref = 1, charge_ref = 2, units = 1, limit = h.limit}}
	input := Watch_Replay_Input{request = request, sample = sample, route = 2}
	wire, encoded := encode_watch_input(input)
	if !testing.expect(t, encoded) {return}
	read, decoded := decode_watch_input(wire[:])
	if !testing.expect(t, decoded) {return}
	result := replay_watch_input(&engine, &scratch, reserved, read)
	testing.expect(t, result.committed && result.effect.kind == .Launch && result.effect.key == key)
	other := reserved.header
	reserved.header.watch = .Window
	result = replay_watch_input(&engine, &scratch, reserved, read)
	testing.expect(t, !result.committed && result.effect.kind == .None)
	testing.expect(t, engine.header == other && engine.attempt_n == 0)
}
