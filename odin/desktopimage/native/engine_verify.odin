#+build darwin
package imagenative

import di ".."

@(private)
Engine_Verification :: struct {
	produced: Engine_Produced,
	verified: Engine_Verified,
	approval: Engine_Approval,
	expected: di.Image_Manifest,
	fresh: di.Manifest_Observations,
}

@(private)
engine_verify_step :: proc(r: ^Engine_Run, v: ^Engine_Verification, e: di.Effect) -> Engine_Outcome {
	f, d := r.fx, r.fx.data
	g := r.input.grant
	copying := g.operation == .Handoff
	at := Engine_Files_At.Copy if copying else Engine_Files_At.Candidate
	#partial switch e {
	case .Verify_Grant, .Handoff_Grant:
		return f.consume(d, g)
	case .Candidate_Records, .Copy_Records:
		if copying {
			candidate, checked := engine_read(r, .Candidate)
			if engine_bad(checked) do return checked
			if candidate.set != v.verified.set do return engine_refuse(.Stale)
			if o := engine_current(r); engine_bad(o) do return o
			if o := f.copy_candidate(d, r.boundary, candidate.set); engine_bad(o) do return o
		}
		records, o := engine_read(r, at)
		if engine_bad(o) do return o
		r.set = records.set
		if r.set.parent != g.parent || (!copying && r.set != v.produced.set) ||
		   (copying && (!engine_content_equal(r.set, v.verified.set) || !engine_copy_distinct(v.verified.set, r.set))) {
			return engine_refuse(.Stale)
		}
		parsed, err := di.decode_image_manifest(records.manifest, g.manifest, r.input.authority, r.input.stage)
		if err != .None do return engine_refuse(err)
		if parsed.observations.image != engine_measurement(r.set.image) ||
		   parsed.observations.asset != r.input.asset || parsed.submissions != v.produced.submissions {
			return engine_refuse(.Stale)
		}
		if o = engine_compare(r, records, g.manifest, v.produced.submissions, &parsed.observations); engine_bad(o) do return o
		v.expected = parsed
		r.image = r.set.image
	case .Candidate_Image, .Copy_Image:
		return engine_final_dmg(r, v.produced.submissions.image.id, &v.fresh)
	case .Attach_Candidate, .Attach_Copy:
		return engine_tool(r, .Attach, .DMG)
	case .Observe_Candidate, .Observe_Copy:
		if o := engine_mounted(r, &v.expected.observations.inventory, v.produced.submissions.app.id, &v.fresh);
		   engine_bad(o) do return o
		// Compare the independent walk and checks before accepting mounted
		// evidence. Detach on mismatch is containment, not forward progress.
		v.fresh.asset = r.input.asset
		v.fresh.image = engine_measurement(r.image)
		v.fresh.sidecar = r.set.checksum.digest
		if v.fresh != v.expected.observations do return engine_refuse(.Stale)
	case .Detach_Candidate, .Detach_Copy:
		return engine_tool(r, .Detach, .DMG)
	case .Candidate_Reopen, .Copy_Reopen:
		records, o := engine_read(r, at)
		if engine_bad(o) do return o
		if records.set != r.set do return engine_refuse(.Stale)
		if e == .Copy_Reopen && r.input.authority.request.namespace == .Release {
			err := di.verify_release_handoff(records.manifest, g.manifest, r.input.authority, r.input.stage,
			                               v.produced.submissions, &v.fresh, records.checksum,
			                               v.approval.binding, g.destination)
			return engine_ok() if err == .None else engine_refuse(err)
		}
		return engine_compare(r, records, g.manifest, v.produced.submissions, &v.fresh)
	case:
		return engine_refuse(.Invalid)
	}
	return engine_ok()
}

// Fresh-process verification. Produced must be retrieved independently from
// the issuance owner, and checked again by validate_produced. The candidate
// neither supplies the issuance nor participates in grant authentication.
engine_verify :: proc(input: ^Engine_Input, effects: ^Engine_Effects, produced: Engine_Produced) -> Engine_Result {
	a, o := engine_input(input, .Verify)
	if engine_bad(o) do return {outcome = o}
	f := effects
	if !engine_effects_valid(f) || f.validate_produced == nil do return {outcome = engine_refuse(.Invalid)}
	if !engine_produced_valid(input, produced) do return {outcome = engine_refuse(.Authority)}
	if o = f.validate_produced(f.data, produced); engine_bad(o) do return {outcome = engine_normalize(o)}
	machine, ok := engine_prefix(.Candidate_Close)
	if !ok do return {outcome = engine_refuse(.Invalid)}
	r := Engine_Run{input = input, fx = f, machine = machine, tool_authority = a}
	v := Engine_Verification{produced = produced}
	for n := u8(di.Effect.Verify_Grant); n <= u8(di.Effect.Candidate_Reopen); n += 1 {
		e := di.Effect(n)
		if !engine_enter(&r, e) do return engine_stop(&r, {.Unknown, .Invalid, .None})
		if e != .Verify_Grant {
			if o = engine_current(&r); engine_bad(o) do return engine_stop(&r, o, true)
		}
		done, failed := engine_complete(&r, engine_verify_step(&r, &v, e))
		if !done do return failed
	}
	r.result.row, r.result.outcome = di.snapshot(r.machine), engine_ok()
	r.result.verified = {input.grant, produced, r.set}
	return r.result
}
