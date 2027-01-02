#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"

@(private)
engine_measurement :: proc(f: Engine_File) -> di.Image_Measurement {
	return {f.size, f.digest}
}

@(private)
engine_set_valid :: proc(s: Engine_Set, with_cask: bool) -> bool {
	if with_cask != (s.cask != {} || s.casks_dir != {}) do return false
	if with_cask && (!engine_file(s.cask) || s.cask.size > dd.MAX_RECORD_BYTES || !root_pin_valid(s.casks_dir)) do return false
	if !root_pin_valid(s.parent) || !root_pin_valid(s.root) || !engine_file(s.image) ||
	   !engine_file(s.checksum) || !engine_file(s.manifest) ||
	   s.checksum.size > u64(size_of(di.Image_Checksum)) || s.manifest.size > di.IMAGE_MANIFEST_MAX_BYTES {
		return false
	}
	ids := [7]dd.Root_ID{s.parent, s.root, s.image.id, s.checksum.id, s.manifest.id, s.casks_dir, s.cask.id}
	for i in 1 ..< (len(ids) if with_cask else 5) {
		if ids[i].device != s.parent.device do return false
		for other in ids[:i] {
			if other == ids[i] do return false
		}
	}
	return true
}

@(private)
engine_content_equal :: proc(a, b: Engine_Set) -> bool {
	return engine_measurement(a.image) == engine_measurement(b.image) &&
		engine_measurement(a.checksum) == engine_measurement(b.checksum) &&
		engine_measurement(a.manifest) == engine_measurement(b.manifest) &&
		engine_measurement(a.cask) == engine_measurement(b.cask)
}

@(private)
engine_copy_distinct :: proc(a, b: Engine_Set) -> bool {
	ids := [4]dd.Root_ID{a.root, a.image.id, a.checksum.id, a.manifest.id}
	for id in ids {
		if id == b.root || id == b.image.id || id == b.checksum.id || id == b.manifest.id ||
		   id == b.parent || id == b.casks_dir || id == b.cask.id {
			return false
		}
	}
	return true
}

@(private)
engine_record_bytes :: proc(file: Engine_File, bytes: []u8) -> bool {
	return file.size == u64(len(bytes)) && file.digest == dd.digest_bytes(bytes)
}

@(private)
engine_records :: proc(records: Engine_Records, with_cask: bool) -> Engine_Outcome {
	if !engine_set_valid(records.set, with_cask) ||
	   !engine_record_bytes(records.set.checksum, records.checksum) ||
	   !engine_record_bytes(records.set.manifest, records.manifest) ||
	   (with_cask && !engine_record_bytes(records.set.cask, records.cask)) ||
	   (!with_cask && len(records.cask) != 0) {
		return engine_refuse(.Identity)
	}
	return engine_ok()
}

@(private)
engine_read :: proc(r: ^Engine_Run, at: Engine_Files_At) -> (Engine_Records, Engine_Outcome) {
	if o := engine_current(r); engine_bad(o) do return {}, o
	records, o := r.fx.read_set(r.fx.data, r.boundary, at)
	if engine_bad(o) do return {}, o
	if o = engine_records(records, at == .Copy_With_Cask || at == .Sealed || at == .Durable); engine_bad(o) do return {}, o
	return records, engine_ok()
}

@(private)
engine_submissions :: proc(r: ^Engine_Run, signed_image: Engine_File) -> di.Manifest_Submissions {
	sub := r.result.submissions
	g := r.input.grant
	return {
		app = {g.request, g.attempt, sub[0].reply.id, .App_Zip, engine_measurement(r.zip), .Accepted},
		image = {g.request, g.attempt, sub[1].reply.id, .Signed_Image, engine_measurement(signed_image), .Accepted},
	}
}

@(private)
engine_produced_valid :: proc(input: ^Engine_Input, p: Engine_Produced) -> bool {
	if !engine_grant_valid(p.grant, .Produce, input.authority) ||
	   !engine_set_valid(p.set, false) || p.grant.parent != p.set.parent ||
	   p.grant.run != input.grant.run ||
	   p.set.manifest.digest != input.grant.manifest || p.grant.nonce == input.grant.nonce {
		return false
	}
	a, b := p.receipts[0], p.receipts[1]
	if a.invocation == {} || b.invocation == {} || a.invocation == b.invocation ||
	   a.kind != .App_Zip || b.kind != .DMG || a.reply.id == b.reply.id {
		return false
	}
	submissions := [2]di.Image_Submission{p.submissions.app, p.submissions.image}
	for sub, i in submissions {
		receipt := p.receipts[i]
		kind := di.Submission_Kind.App_Zip if i == 0 else di.Submission_Kind.Signed_Image
		if sub.kind != kind || sub.verdict != .Accepted || sub.id == {} ||
		   sub.input.length == 0 || sub.input.length > u64(max(i64)) || sub.input.digest == {} ||
		   sub.attempt != p.grant.attempt || sub.request != p.grant.request ||
		   receipt.attempt != sub.attempt || receipt.request_digest != sub.request ||
		   receipt.reply != (Notary_Reply{sub.id, .Accepted}) || receipt.input_digest != sub.input.digest {
			return false
		}
	}
	return p.submissions.app.input.digest != p.submissions.image.input.digest &&
		p.set.image.digest != p.submissions.app.input.digest && p.set.image.digest != p.submissions.image.input.digest
}

@(private)
engine_verified_valid :: proc(input: ^Engine_Input, v: Engine_Verified) -> bool {
	return engine_produced_valid(input, v.produced) &&
		engine_grant_valid(v.grant, .Verify, input.authority) &&
		v.grant.manifest == input.grant.manifest && v.grant.parent == v.set.parent &&
		v.grant.run == input.grant.run && v.grant.nonce != v.produced.grant.nonce &&
		v.grant.nonce != input.grant.nonce && v.set == v.produced.set
}

@(private)
engine_approval_valid :: proc(input: ^Engine_Input, v: Engine_Verified, a: Engine_Approval) -> bool {
	g := input.grant
	return a.reviewer != {} && a.reviewer != v.produced.grant.caller && a.decision != {} && a.decision == g.review && a.verification == v.grant.nonce &&
		a.binding == (di.Manifest_Handoff_Binding{
			g.request, g.manifest, g.attempt, input.asset, engine_measurement(v.set.image), g.destination,
		})
}

@(private)
engine_compare :: proc(r: ^Engine_Run, records: Engine_Records, pin: dd.Digest,
                       retained: di.Manifest_Submissions, fresh: ^di.Manifest_Observations) -> Engine_Outcome {
	a, stage := r.input.authority, r.input.stage
	err: dd.Error
	if a.request.namespace == .Release {
		err = di.verify_release_manifest(records.manifest, pin, a, stage, retained, fresh, records.checksum)
	} else {
		err = di.verify_image_manifest(records.manifest, pin, a, stage, retained, fresh, records.checksum)
	}
	return engine_ok() if err == .None else engine_refuse(err)
}
