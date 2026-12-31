#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

@(private)
Engine_Production :: struct {
	source: ^local.Release_Source,
	signed, stapled: Engine_App,
	signed_image: Engine_File,
	observed, mounted: di.Manifest_Observations,
	checksum: di.Image_Checksum,
	manifest: dd.Digest,
	submissions: di.Manifest_Submissions,
}

@(private)
engine_prepared_source :: proc(r: ^Engine_Run) -> (^local.Release_Source, Engine_Outcome) {
	source, o := r.fx.read_source(r.fx.data, r.boundary, r.input.source)
	if engine_bad(o) do return nil, o
	req := r.input.authority.request
	if source == nil || source.build != req.build || source.bundle != req.bundle ||
	   source.target != req.target || string(source.revision[:]) != req.revision ||
	   source.description != r.input.stage^ {
		return nil, engine_refuse(.Pin)
	}
	for member, i in source.description.members {
		bytes := source.files[i]
		if member.kind == .Directory {
			if len(bytes) != 0 do return nil, engine_refuse(.Membership)
		} else if u64(len(bytes)) != member.length || dd.digest_bytes(bytes) != member.digest ||
		          (member.kind == .Executable && !local.release_valid_image(bytes)) {
			return nil, engine_refuse(.Identity)
		}
	}
	return source, engine_ok()
}

@(private)
engine_after_staple :: proc(signed, stapled: Engine_App) -> bool {
	if signed.root != stapled.root || signed.subject == stapled.subject do return false
	at := 0
	for i in 0 ..< int(stapled.inventory.count) {
		m := stapled.inventory.members[i]
		if m.kind == .Ticket do continue
		if at >= int(signed.inventory.count) || signed.inventory.members[at] != m do return false
		at += 1
	}
	return at == int(signed.inventory.count)
}

@(private)
engine_same_app :: proc(r: ^Engine_Run, expected: Engine_App, stapled: bool) -> Engine_Outcome {
	now, _, o := engine_walk(r, false, stapled)
	if engine_bad(o) do return o
	return engine_ok() if now == expected else engine_refuse(.Stale)
}

@(private)
engine_production_step :: proc(r: ^Engine_Run, p: ^Engine_Production, e: di.Effect) -> Engine_Outcome {
	f, d := r.fx, r.fx.data
	a, stage := r.input.authority, r.input.stage
	o := engine_ok()
	targets := ENGINE_TARGETS
	#partial switch e {
	case .Produce_Grant:
		return f.consume(d, r.input.grant)
	case .Build_Argv:
		p.source, o = engine_prepared_source(r)
	case .Darwin_Stage, .Creation_Pins, .Source_Custody:
		// read_release_source verified all three in the single locked read
		// that supplied Build_Argv. current separately checks running custody.
		if p.source == nil do return engine_refuse(.Pin)
	case .Explicit_Keychain:
		keychain, checked := f.keychain(d, r.boundary)
		if engine_bad(checked) do return checked
		if !keychain_current(r.input.policy.signing, keychain) do return engine_refuse(.Authority)
	case .Source_Recheck:
		p.source, o = engine_prepared_source(r)
	case .Private_Copy:
		if o = f.copy_source(d, r.boundary, p.source); engine_bad(o) do return o
		if o = engine_current(r); engine_bad(o) do return o
		copy, walked := f.walk_stage_copy(d, r.boundary)
		if engine_bad(walked) do return walked
		if copy.members != stage.members || !root_pin_valid(copy.root) ||
		   copy.root.device != r.input.grant.parent.device {
			return engine_refuse(.Stale)
		}
		for member, i in copy.members {
			if u64(len(copy.files[i])) != member.length ||
			   (member.kind != .Directory && dd.digest_bytes(copy.files[i]) != member.digest) {
				return engine_refuse(.Stale)
			}
		}
		r.app_root = copy.root
	case .Sign_Storage, .Sign_Cli, .Sign_Main, .Sign_Outer:
		return engine_tool(r, .Sign, targets[int(e)-int(di.Effect.Sign_Storage)])
	case .Verify_Storage, .Verify_Cli, .Verify_Main, .Verify_Outer:
		if e == .Verify_Storage {
			p.signed, _, o = engine_walk(r, false, false)
			if engine_bad(o) do return o
		} else if o = engine_same_app(r, p.signed, false); engine_bad(o) do return o
		target := targets[int(e)-int(di.Effect.Verify_Storage)]
		if o = engine_tool(r, .Verify_Signature, target); engine_bad(o) do return o
		if _, o = engine_signature(r, target, p.signed, false); engine_bad(o) do return o
		return engine_same_app(r, p.signed, false)
	case .App_Zip, .App_Accept, .App_Staple:
		if o = engine_same_app(r, p.signed, false); engine_bad(o) do return o
		if e == .App_Staple do return engine_tool(r, .Staple, .App)
		if o = engine_tool(r, .Zip if e == .App_Zip else .Submit, .App); engine_bad(o) do return o
		o = engine_same_app(r, p.signed, false)
		if e == .App_Accept && engine_bad(o) do return {.Unknown, o.primary, o.cleanup}
	case .App_Ticket:
		p.stapled, _, o = engine_walk(r, false, true)
		if engine_bad(o) do return o
		if !engine_after_staple(p.signed, p.stapled) do return engine_refuse(.Stale)
		if o = engine_tool(r, .Validate_Ticket, .App); engine_bad(o) do return o
		p.observed.app_ticket = {r.result.submissions[0].reply.id, p.stapled.subject, .Passed}
		return engine_same_app(r, p.stapled, true)
	case .App_Recheck:
		for target, i in ENGINE_TARGETS {
			if o = engine_tool(r, .Verify_Signature, target); engine_bad(o) do return o
			p.observed.signatures[di.Code_Target(i)], o = engine_signature(r, target, p.stapled, false)
			if engine_bad(o) do return o
		}
		return engine_same_app(r, p.stapled, true)
	case .App_Assess:
		if o = engine_tool(r, .Assess, .App); engine_bad(o) do return o
		p.observed.app_assessment = {.Execute, p.stapled.subject, .Passed}
		return engine_same_app(r, p.stapled, true)
	case .Freeze_App:
		p.observed.inventory = p.stapled.inventory
		return engine_same_app(r, p.stapled, true)
	case .Create_Dmg:
		if o = engine_same_app(r, p.stapled, true); engine_bad(o) do return o
		if o = engine_tool(r, .Create_Image, .DMG); engine_bad(o) do return o
		return engine_same_app(r, p.stapled, true)
	case .Sign_Dmg:
		o = engine_tool(r, .Sign, .DMG)
		p.signed_image = r.image
	case .Verify_Dmg_Signature, .Dmg_Recheck:
		if o = engine_tool(r, .Verify_Signature, .DMG); engine_bad(o) do return o
		p.observed.signatures[.Image], o = engine_signature(r, .DMG, {}, false)
	case .Dmg_Accept:
		if o = engine_tool(r, .Submit, .DMG); engine_bad(o) do return o
		p.submissions = engine_submissions(r, p.signed_image)
	case .Dmg_Staple:
		return engine_tool(r, .Staple, .DMG)
	case .Dmg_Ticket:
		if o = engine_tool(r, .Validate_Ticket, .DMG); engine_bad(o) do return o
		p.observed.image_ticket = {p.submissions.image.id, r.image.digest, .Passed}
	case .Dmg_Assess:
		if o = engine_tool(r, .Assess, .DMG); engine_bad(o) do return o
		p.observed.image_assessment = {.Open_Primary_Signature, r.image.digest, .Passed}
	case .Verify_Image:
		return engine_tool(r, .Verify_Image, .DMG)
	case .Attach_Production:
		return engine_tool(r, .Attach, .DMG)
	case .Observe_Production:
		p.mounted = p.observed
		if o = engine_mounted(r, &p.stapled.inventory, p.submissions.app.id, &p.mounted); engine_bad(o) do return o
		if p.mounted != p.observed do return engine_refuse(.Stale)
	case .Detach_Production:
		return engine_tool(r, .Detach, .DMG)
	case .Measure_Final:
		measured, checked := engine_measure(r, .Image, r.input.paths.dmg)
		if engine_bad(checked) do return checked
		if measured != r.image do return engine_refuse(.Stale)
		p.observed.image, p.observed.asset = engine_measurement(measured), r.input.asset
	case .Checksum:
		checksum, err := di.image_checksum(a.request.version, p.observed.asset, p.observed.image)
		if err != .None do return engine_refuse(err)
		p.checksum = checksum
		bytes := p.checksum.bytes[:p.checksum.size]
		p.observed.sidecar = dd.digest_bytes(bytes)
		return f.write_record(d, r.boundary, .Checksum, bytes)
	case .Manifest:
		manifest, err := di.make_image_manifest(a, stage, p.submissions, &p.observed)
		if err != .None do return engine_refuse(err)
		record, digest, encoded := di.encode_image_manifest(&manifest, a, stage, r.input.allocator)
		if encoded != .None do return {.Failed, encoded, .None}
		o = f.write_record(d, r.boundary, .Manifest, record)
		delete(record, r.input.allocator)
		p.manifest = digest
	case .Candidate_Close:
		if o = f.close_candidate(d, r.boundary); engine_bad(o) do return o
		records, checked := engine_read(r, .Candidate)
		if engine_bad(checked) do return checked
		if records.set.image != r.image || records.set.parent != r.input.grant.parent ||
		   records.set.manifest.digest != p.manifest {
			return engine_refuse(.Stale)
		}
		r.set = records.set
		return engine_compare(r, records, p.manifest, p.submissions, &p.observed)
	case:
		return engine_refuse(.Invalid)
	}
	return o
}

// Consume a production grant and create a closed private candidate. The
// issuer retains the returned Produced independently of the candidate files.
engine_produce :: proc(input: ^Engine_Input, effects: ^Engine_Effects) -> Engine_Result {
	a, o := engine_input(input, .Produce)
	if engine_bad(o) do return {outcome = o}
	f, source, req := effects, input.source, input.authority.request
	if !engine_effects_valid(f) || f.read_source == nil || f.copy_source == nil || f.walk_stage_copy == nil ||
	   f.keychain == nil || f.write_record == nil || f.close_candidate == nil || source == nil {
		return {outcome = engine_refuse(.Invalid)}
	}
	if source.workspace.id != input.grant.workspace || source.metadata_owner.id != input.grant.metadata_owner ||
	   source.build != req.build || source.bundle != req.bundle || source.tree != req.stage_tree ||
	   source.version != req.version || source.build_number != req.build_number || source.revision != req.revision ||
	   source.target != req.target {
		return {outcome = engine_refuse(.Pin)}
	}
	machine, ok := engine_prefix(.None)
	if !ok do return {outcome = engine_refuse(.Invalid)}
	r := Engine_Run{input = input, fx = f, machine = machine, tool_authority = a}
	p: Engine_Production
	for n := u8(di.Effect.Produce_Grant); n <= u8(di.Effect.Candidate_Close); n += 1 {
		e := di.Effect(n)
		if !engine_enter(&r, e) do return engine_stop(&r, {.Unknown, .Invalid, .None})
		if e != .Produce_Grant {
			if o = engine_current(&r); engine_bad(o) do return engine_stop(&r, o, true)
		}
		done, failed := engine_complete(&r, engine_production_step(&r, &p, e))
		if !done do return failed
	}
	r.result.row, r.result.outcome = di.snapshot(r.machine), engine_ok()
	r.result.produced = {input.grant, r.set, p.submissions, r.result.submissions}
	return r.result
}
