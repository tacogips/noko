#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"

@(private)
engine_handoff_step :: proc(r: ^Engine_Run, v: ^Engine_Verification, e: di.Effect) -> Engine_Outcome {
	f, d := r.fx, r.fx.data
	#partial switch e {
	case .Cask:
		a := r.input.allocator
		text, err := dd.render_cask(.Planned_DMG, {
			version = r.input.authority.request.version, digest = r.image.digest, finalized = true,
		}, a)
		if err != .None do return {.Failed, err, .None}
		bytes := transmute([]u8)text
		digest := dd.digest_bytes(bytes)
		size := u64(len(bytes))
		o := f.write_record(d, r.boundary, .Cask, bytes)
		delete(text, a)
		if engine_bad(o) do return o
		records, checked := engine_read(r, .Copy_With_Cask)
		if engine_bad(checked) do return checked
		expected := r.set
		expected.cask, expected.casks_dir = records.set.cask, records.set.casks_dir
		if records.set != expected || records.set.cask.digest != digest || records.set.cask.size != size {
			return engine_refuse(.Stale)
		}
		r.set = records.set
	case .Seal_Set:
		if o := f.seal(d, r.boundary, r.set); engine_bad(o) do return o
		records, o := engine_read(r, .Sealed)
		if engine_bad(o) do return o
		if records.set != r.set do return engine_refuse(.Stale)
		return engine_compare(r, records, r.input.grant.manifest, v.produced.submissions, &v.fresh)
	case .Move:
		r.move_attempted = true
		dest, o := f.move_exclusive(d, r.boundary, r.set, r.input.grant.destination)
		r.occupied = dest == .Occupied
		if dest == .Unknown || dest == .Moved && engine_bad(o) {
			return {.Unknown, .Recovery_Required if o.primary == .None else o.primary, o.cleanup}
		}
		if r.occupied do return {.Refused, .Busy, o.cleanup}
		if engine_bad(o) do return o
		if dest != .Moved do return {.Unknown, .Invalid, .None}
	case .Parent_Sync:
		return f.sync_parent(d, r.boundary, r.set)
	case .Durable_Reopen:
		records, o := engine_read(r, .Durable)
		if engine_bad(o) do return o
		if records.set != r.set do return engine_refuse(.Stale)
		return engine_compare(r, records, r.input.grant.manifest, v.produced.submissions, &v.fresh)
	case:
		return engine_verify_step(r, v, e)
	}
	return engine_ok()
}

// Moves exactly the verified and sealed destination copy. Completion here is
// only durable reopen in the child. The launcher must call engine_finish.
engine_handoff :: proc(input: ^Engine_Input, effects: ^Engine_Effects,
                       verified: Engine_Verified, approval: Engine_Approval) -> Engine_Result {
	a, o := engine_input(input, .Handoff)
	if engine_bad(o) do return {outcome = o}
	f := effects
	if !engine_effects_valid(f) || f.validate_produced == nil || f.validate_verified == nil ||
	   f.validate_approval == nil || f.copy_candidate == nil || f.write_record == nil ||
	   f.seal == nil || f.move_exclusive == nil || f.sync_parent == nil {
		return {outcome = engine_refuse(.Invalid)}
	}
	if !engine_verified_valid(input, verified) || !engine_approval_valid(input, verified, approval) {
		return {outcome = engine_refuse(.Authority)}
	}
	if o = f.validate_produced(f.data, verified.produced); engine_bad(o) do return {outcome = engine_normalize(o)}
	if o = f.validate_verified(f.data, verified); engine_bad(o) do return {outcome = engine_normalize(o)}
	if o = f.validate_approval(f.data, approval); engine_bad(o) do return {outcome = engine_normalize(o)}
	machine, ok := engine_prefix(.Candidate_Reopen)
	if !ok || !engine_commit(&machine, .Review_Approval, engine_class(.Review_Approval)) {
		return {outcome = engine_refuse(.Invalid)}
	}
	r := Engine_Run{input = input, fx = f, machine = machine, tool_authority = a}
	v := Engine_Verification{produced = verified.produced, verified = verified, approval = approval}
	for n := u8(di.Effect.Handoff_Grant); n <= u8(di.Effect.Durable_Reopen); n += 1 {
		e := di.Effect(n)
		if !engine_enter(&r, e) do return engine_stop(&r, {.Unknown, .Invalid, .None})
		if e != .Handoff_Grant {
			if o = engine_current(&r); engine_bad(o) do return engine_stop(&r, o, true)
		}
		done, failed := engine_complete(&r, engine_handoff_step(&r, &v, e))
		if !done do return failed
	}
	r.result.row, r.result.outcome = di.snapshot(r.machine), engine_ok()
	r.result.moved = {input.grant, verified, approval, r.set}
	return r.result
}

@(private)
engine_launcher_current :: proc(f: ^Engine_Launcher, g: Engine_Grant, e: di.Effect, clock: ^u64) -> Engine_Outcome {
	observed, now, o := f.current(f.data, {g, e})
	if engine_bad(o) do return o
	if observed != g || now == 0 || now < clock^ do return engine_refuse(.Authority)
	if now >= g.deadline do return engine_refuse(.Timeout)
	clock^ = now
	return engine_ok()
}

@(private)
engine_launcher_stop :: proc(m: ^di.Machine, e: di.Effect, o: Engine_Outcome) -> Engine_Result {
	_ = engine_commit(m, e, {completion = .Unknown})
	failure := engine_normalize(o)
	failure.status = .Unknown
	return {row = di.snapshot(m^), outcome = failure}
}

@(private)
engine_unconfirmed_move :: proc(o: Engine_Outcome) -> Engine_Result {
	failure := engine_normalize(o)
	failure.status = .Unknown
	return {outcome = failure}
}

@(private)
engine_reinspect_records :: proc(input: ^Engine_Input, moved: Engine_Moved, records: Engine_Records) -> Engine_Outcome {
	if o := engine_records(records, true); engine_bad(o) do return o
	if records.set != moved.set do return engine_refuse(.Stale)
	image := engine_measurement(records.set.image)
	version := input.authority.request.version
	checksum, checksum_error := di.image_checksum(version, input.asset, image)
	if checksum_error != .None do return engine_refuse(checksum_error)
	if string(records.checksum) != string(checksum.bytes[:checksum.size]) do return engine_refuse(.Record)
	manifest, manifest_error := di.decode_image_manifest(records.manifest, input.grant.manifest, input.authority, input.stage)
	if manifest_error != .None do return engine_refuse(manifest_error)
	if manifest.observations.image != image || manifest.observations.asset != input.asset ||
	   manifest.submissions != moved.verified.produced.submissions {
		return engine_refuse(.Stale)
	}
	cask, cask_error := dd.render_cask(.Planned_DMG, {version = version, digest = image.digest, finalized = true}, input.allocator)
	if cask_error != .None do return {.Failed, cask_error, .None}
	defer delete(cask, input.allocator)
	return engine_ok() if string(records.cask) == cask else engine_refuse(.Stale)
}

// Launcher-only completion. The launcher must retain the original grant,
// validate the exact child issuance and quarantine on any incomplete result.
engine_finish :: proc(input: ^Engine_Input, launcher: ^Engine_Launcher, moved: Engine_Moved) -> Engine_Result {
	_, o := engine_input(input, .Handoff)
	if engine_bad(o) do return engine_unconfirmed_move(o)
	f := launcher
	if f == nil || f.current == nil || f.validate_moved == nil || f.waited == nil ||
	   f.reinspect == nil || f.reserve_receipt == nil {
		return engine_unconfirmed_move(engine_refuse(.Invalid))
	}
	if moved.grant != input.grant || !engine_verified_valid(input, moved.verified) ||
	   !engine_approval_valid(input, moved.verified, moved.approval) || !engine_set_valid(moved.set, true) ||
	   moved.set.parent != input.grant.parent || !engine_copy_distinct(moved.verified.set, moved.set) {
		return engine_unconfirmed_move(engine_refuse(.Authority))
	}
	before_cask := moved.set
	before_cask.cask, before_cask.casks_dir = {}, {}
	if !engine_content_equal(moved.verified.set, before_cask) do return engine_unconfirmed_move(engine_refuse(.Stale))
	if o = f.validate_moved(f.data, moved); engine_bad(o) do return engine_unconfirmed_move(o)
	machine, ok := engine_prefix(.Durable_Reopen)
	if !ok do return engine_unconfirmed_move(engine_refuse(.Invalid))
	clock: u64
	exit: Engine_Child_Exit
	for n := u8(di.Effect.Child_Exit); n <= u8(di.Effect.Receipt); n += 1 {
		e := di.Effect(n)
		if o = engine_launcher_current(f, moved.grant, e, &clock); engine_bad(o) {
			return engine_launcher_stop(&machine, e, o)
		}
		#partial switch e {
		case .Child_Exit:
			exit, o = f.waited(f.data, moved)
			if !engine_bad(o) && (exit.child == {} || exit.handoff_nonce != moved.grant.nonce ||
			   !exit.clean_exit || !exit.reaped || !exit.descendants_gone) { o = engine_refuse(.Identity) }
		case .Launcher_Reinspect:
			records: Engine_Records
			records, o = f.reinspect(f.data, moved)
			if !engine_bad(o) do o = engine_reinspect_records(input, moved, records)
		case .Receipt:
			o = f.reserve_receipt(f.data, moved, exit)
		}
		if engine_bad(o) do return engine_launcher_stop(&machine, e, o)
		if o = engine_launcher_current(f, moved.grant, e, &clock); engine_bad(o) {
			return engine_launcher_stop(&machine, e, o)
		}
		if !engine_commit(&machine, e, engine_class(e)) {
			return engine_launcher_stop(&machine, e, engine_refuse(.Invalid))
		}
	}
	return {row = di.snapshot(machine), outcome = engine_ok(), receipt = {moved, exit.child}}
}
