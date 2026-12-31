package youtube

import "core:mem"
import sa "../socialauth"
import fx "../soceffects"
import "spec"

// The caller supplies the verified catalog coordinate digest for the selected
// native step. These entry points reuse the standalone typed adapter.
saved_preview :: proc(host: ^Host, cmd: spec.Command, coordinate: fx.Digest,
                      out: []byte, allocator: mem.Allocator) -> (int, fx.Outcome) {
	call: Call
	defer call_close(&call)
	if coordinate == {} || !call_open(&call, host, cmd, allocator) {return 2, {category = .Denied}}
	if cmd.mode == .Get {return 0, {category = .Complete}}
	if cmd.mode != .Plan || !journal_ready(&call) {return 2, {category = .Denied}}
	return effect(&call, coordinate, {}, out, allocator)
}

// Binding inspects local policy snapshots and keyed approval records only.
// It performs neither provider preflight nor input-file inspection.
saved_bind :: proc(host: ^Host, cmd: spec.Command, coordinate: fx.Digest,
                   fresh: bool, allocator: mem.Allocator) -> (fx.Digest, bool) {
	call: Call
	defer call_close(&call)
	if coordinate == {} || !call_open(&call, host, cmd, allocator) {return {}, false}
	coordinate := coordinate
	access := &call.access
	if cmd.mode == .Get {
		f := spec.file_of(cmd.operands)
		length := u64le(f.length)
		payload: fx.Digest
		if q, ok := cmd.operands.(spec.Query); ok {
			parts: [32]string
			for p, i in q.pairs[:q.count] {parts[2*i], parts[2*i+1] = p.key, p.value}
			payload = commitment(parts[:2*int(q.count)])
		} else {
			payload = commitment({f.path, string(mem.ptr_to_bytes(&length)), string(f.sha256[:])})
		}
		return commitment({"noko.youtube.saved-read.v1", string(coordinate[:]), string(access.owner[:]),
			string(access.rights[:]), string(access.generation[:]), string(payload[:])}), true
	}
	if cmd.mode != .Apply || !journal_ready(&call) {return {}, false}
	approval, record, loaded := load_approval(&call)
	if !loaded {return {}, false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	input: fx.File_Ref
	plan, built := build_plan(&call, record, coordinate, &input, mem.dynamic_arena_allocator(&arena))
	if !built {return {}, false}
	digest, accepted := fx.check_approval(&call.ctx, &plan, approval, {}, true)
	if !fresh && !accepted {
		launch, known := launch_record(&call, approval.id, {})
		if !known {return {}, false}
		digest, accepted = fx.check_approval(&call.ctx, &plan, approval, launch, false)
	}
	if !accepted {return {}, false}
	return commitment({"noko.youtube.saved-effect.v1", string(digest[:]), string(approval.id[:]),
		string(approval.confirm[:]), string(coordinate[:])}), true
}

// The host supplies separate liveness and active hooks. Its physical join
// owns the buffers. Family status is never a source of host success.
saved_run :: proc(host: ^Host, cmd: spec.Command, coordinate, launch: fx.Digest,
                  out: []byte, allocator: mem.Allocator) -> (int, fx.Outcome) {
	if coordinate == {} || launch == {} || host == nil || host.accounts == nil ||
	   !sa.gate_live(host.accounts.gate) {return 2, {category = .Denied}}
	if cmd.mode == .Get {return run(host, cmd, out, allocator)}
	call: Call
	defer call_close(&call)
	if cmd.mode != .Apply || !call_open(&call, host, cmd, allocator) || !journal_ready(&call) {return 2, {category = .Denied}}
	return effect(&call, coordinate, launch, out, allocator)
}
