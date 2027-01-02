#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

@(private)
engine_tool_error :: proc(r: ^Engine_Run, err: Tool_Error, uncertain: bool) -> Engine_Outcome {
	r.result.tool = err
	primary: dd.Error
	switch err {
	case .None: return engine_ok()
	case .Policy, .Authority: primary = .Authority
	case .Invalid: primary = .Invalid
	case .Identity, .Recycled: primary = .Identity
	case .Bounds: primary = .Bounds
	case .Malformed: primary = .Record
	case .Failed, .Rejected: primary = .IO
	case .Cancelled: primary = .Cancelled
	case .Timeout: primary = .Timeout
	case .Recovery_Required: primary = .Recovery_Required
	}
	return {.Unknown if uncertain || err == .Recovery_Required else .Failed, primary, .None}
}

@(private)
engine_file :: proc(f: Engine_File) -> bool {
	return root_pin_valid(f.id) && f.size > 0 && f.size <= u64(max(i64)) && f.digest != {}
}

@(private)
engine_measure :: proc(r: ^Engine_Run, target: Engine_Measure_Kind, path: string) -> (Engine_File, Engine_Outcome) {
	if o := engine_current(r); engine_bad(o) do return {}, o
	f, o := r.fx.measure(r.fx.data, r.boundary, target, path)
	if engine_bad(o) do return {}, o
	if !engine_file(f) do return {}, engine_refuse(.Identity)
	return f, engine_ok()
}

@(private)
engine_pin :: proc(path: string, f: Engine_File) -> Named_Pin {
	return {path, f.id, f.digest}
}

@(private)
engine_tool_strings :: proc(inv: ^Tool_Invocation, boundary: ^Engine_Boundary) -> (fields: [15 + MAX_TOOL_WORDS]^string) {
	nested := [?]^string{
		&inv.authority.version, &inv.authority.signing_text, &inv.executable.path,
		&inv.keychain.keychain_path, &inv.keychain.selector, &inv.keychain.profile, &inv.keychain.team,
		&inv.subject.path, &inv.entitlements.path, &inv.mountpoint,
		&inv.attachment.image.path, &inv.attachment.mountpoint, &inv.attachment.device,
		&inv.attachment.volume_device, &boundary.grant.destination.leaf,
	}
	copy(fields[:], nested[:])
	for &word, i in inv.words do fields[len(nested)+i] = &word
	return
}

@(private)
engine_tool_unchanged :: proc(original, argument: ^Tool_Invocation, boundary, supplied: ^Engine_Boundary,
                              strings: [15 + MAX_TOOL_WORDS]string) -> bool {
	for field, i in engine_tool_strings(argument, supplied) {
		// Check the header before equality can read through a replaced pointer.
		s := field^
		if len(s) != len(strings[i]) || raw_data(s) != raw_data(strings[i]) do return false
	}
	// Full equality also checks enums, unused words and the tails of both
	// inline buffers. Only a matching header may reach the argv accessor.
	if argument^ != original^ || supplied^ != boundary^ do return false
	expected, count := tool_argv(original)
	actual, actual_count := tool_argv(argument)
	return count >= 2 && count == actual_count && expected == actual
}

@(private)
engine_tool :: proc(r: ^Engine_Run, action: Tool_Action, target: Tool_Target, mounted := false) -> Engine_Outcome {
	if o := engine_current(r); engine_bad(o) do return o
	paths := r.input.paths
	app_path: [MAX_TOOL_PATH]u8
	if mounted {
		n := copy(app_path[:], r.attachment.mountpoint)
		n += copy(app_path[n:], "/" + dd.BUNDLE_NAME)
		paths.app = string(app_path[:n])
	}
	intent := Tool_Intent{action, target, mounted}
	request := Engine_Tool_Request{paths = paths, intent = intent}
	if target == .DMG && action != .Create_Image {
		image, measured := engine_measure(r, .Image, paths.dmg)
		if engine_bad(measured) do return measured
		if r.image != image do return engine_refuse(.Stale)
	}
	#partial switch action {
	case .Submit:
		if target == .App {
			zip, measured := engine_measure(r, .Archive, paths.zip)
			if engine_bad(measured) do return measured
			if zip != r.zip do return engine_refuse(.Stale)
			request.subject = engine_pin(paths.zip, r.zip)
		} else {
			request.subject = engine_pin(paths.dmg, r.image)
		}
	case .Attach:
		request.subject = engine_pin(paths.dmg, r.image)
	case .Detach:
		request.verified_mount = r.verified_mount
	}
	if mounted || action == .Detach do request.attachment = r.attachment
	if o := engine_current(r); engine_bad(o) do return o
	pre, o := r.fx.preflight(r.fx.data, r.boundary, request)
	if engine_bad(o) do return o
	if pre.now < r.clock || pre.invocation_id == {} || r.invocation_count == len(r.invocations) {
		return engine_refuse(.Authority)
	}
	for used in r.invocations[:r.invocation_count] {
		if used == pre.invocation_id do return engine_refuse(.Identity)
	}
	if request.subject != {} && pre.subject != request.subject do return engine_refuse(.Identity)
	pre.prior_app, pre.attachment, pre.verified_mount = r.result.submissions[0], request.attachment, request.verified_mount
	inv, err := build_tool(r.input.policy, r.tool_authority, paths, intent, pre)
	if err != .None do return engine_tool_error(r, err, false)
	argument, boundary := inv, r.boundary
	fields := engine_tool_strings(&argument, &boundary)
	total := 0
	for field in fields {
		limit := dd.MAX_RECORD_BYTES if field == &argument.authority.signing_text else MAX_TOOL_PATH
		if len(field^) < 0 || len(field^) > limit do return engine_tool_error(r, .Bounds, false)
		total += len(field^)
	}
	// Execute borrows these bytes only for this synchronous call. Keep the
	// scratch live through interpretation and retain evidence from inv.
	allocator := r.input.allocator
	storage, allocation := make([]u8, total, allocator)
	if allocation != .None do return engine_refuse(.Allocation)
	defer delete(storage, allocator)
	headers: [len(fields)]string
	offset := 0
	for field, i in fields {
		if len(field^) == 0 {
			field^ = ""
		} else {
			end := offset + len(field^)
			copy(storage[offset:end], field^)
			field^ = string(storage[offset:end])
			offset = end
		}
		headers[i] = field^
	}
	if o = engine_current(r); engine_bad(o) do return o
	r.invocations[r.invocation_count] = inv.id
	r.invocation_count += 1
	index := 1 if target == .DMG else 0
	#partial switch action {
	case .Attach: r.attach_invocation, r.attach_subject, r.mountpoint_id = inv.id, inv.subject, inv.mountpoint_id
	case .Submit:
		file := r.image if target == .DMG else r.zip
		r.result.submission_dispatches[index] = {inv.id, .DMG if target == .DMG else .App_Zip, engine_measurement(file)}
	}
	execution, observed, executed := r.fx.execute(r.fx.data, boundary, &argument)
	unchanged := engine_tool_unchanged(&inv, &argument, &r.boundary, &boundary, headers)
	// Until the executor proves that nothing started, all unestablished
	// submission and mount results need reconciliation.
	critical := action == .Submit || action == .Attach || action == .Detach
	bound := execution.invocation == inv.id && execution.attempt == inv.authority.attempt &&
		execution.request_digest == inv.authority.request_digest && execution.intent == inv.intent &&
		execution.scope == inv.authority.scope
	not_started := unchanged && bound && execution.state == .Not_Started && execution.cleanup_clean
	started := !not_started
	process_uncertain := started && (!bound || !execution.reaped || !execution.cleanup_clean ||
		execution.state < .Exited || execution.state >= .Unknown)
	uncertain := process_uncertain || (started && (critical || !unchanged))
	if action == .Attach && not_started do r.attach_invocation, r.attach_subject, r.mountpoint_id = {}, {}, {}
	if action == .Submit && started && bound && unchanged && !execution.stdout_overflow {
		// An ID parsed here is only a diagnostic hint, even on denial.
		reply, parsed := parse_notary_reply(execution.stdout)
		if parsed == .None do r.result.notary_ids[index] = reply.id
	}
	if engine_bad(executed) {
		if uncertain {
			return {.Unknown, executed.primary, executed.cleanup}
		}
		return executed
	}
	if !unchanged do return engine_tool_error(r, .Identity, uncertain)
	if execution.state == .Exited && execution.started < r.clock {
		return engine_tool_error(r, .Identity, uncertain)
	}
	receipt, result := interpret_tool_result(&inv, execution, observed)
	if result != .None do return engine_tool_error(r, result, uncertain)
	r.clock = execution.finished
	// Preserve proven ownership and accepted submission tuples even when a
	// later measurement, recheck or acknowledgement fails.
	#partial switch action {
	case .Attach: r.attachment = receipt.attachment
	case .Detach:
		r.attachment, r.verified_mount, r.attach_invocation = {}, {}, {}
		r.attach_subject, r.mountpoint_id = {}, {}
	case .Submit: r.result.submissions[index] = receipt.submission
	}
	if o = engine_current(r); engine_bad(o) {
		if critical do return {.Unknown, o.primary, o.cleanup}
		return o
	}
	if target == .DMG {
		image, measured := engine_measure(r, .Image, paths.dmg)
		changes := action == .Create_Image || action == .Sign || action == .Staple
		if engine_bad(measured) {
			if critical do return {.Unknown, measured.primary, measured.cleanup}
			return measured
		}
		if (!changes && image != r.image) || (changes && image.digest == r.image.digest) {
			return {.Unknown if critical else .Refused, .Stale, .None}
		}
		r.image = image
	}
	if action == .Zip {
		r.zip, o = engine_measure(r, .Archive, paths.zip)
		if engine_bad(o) do return o
	}
	if action == .Submit && target == .App {
		zip, measured := engine_measure(r, .Archive, paths.zip)
		if engine_bad(measured) do return {.Unknown, measured.primary, measured.cleanup}
		if zip != r.zip do return {.Unknown, .Stale, .None}
	}
	return engine_ok()
}

@(private)
ENGINE_TARGETS :: [4]Tool_Target{.Storage, .CLI, .Main, .App}

@(private)
Engine_App :: struct {
	root: dd.Root_ID,
	inventory: di.Final_Inventory,
	subject: dd.Digest,
	roles: [dd.Role]dd.Digest,
}

@(private)
engine_walk :: proc(r: ^Engine_Run, mounted, stapled: bool) -> (Engine_App, Mount_Observation, Engine_Outcome) {
	if o := engine_current(r); engine_bad(o) do return {}, {}, o
	path := r.input.paths.app
	app_path: [MAX_TOOL_PATH]u8
	if mounted {
		n := copy(app_path[:], r.attachment.mountpoint)
		n += copy(app_path[n:], "/" + dd.BUNDLE_NAME)
		path = string(app_path[:n])
	}
	walk, o := r.fx.walk_app(r.fx.data, r.boundary, path, r.attachment)
	if engine_bad(o) do return {}, {}, o
	if !walk.only_noko_app || !walk.seal_valid || !root_pin_valid(walk.root) do return {}, {}, engine_refuse(.Identity)
	if mounted {
		if walk.root.device != r.attachment.mounted_root.device || walk.root == r.attachment.mounted_root {
			return {}, {}, engine_refuse(.Identity)
		}
	} else if walk.root != r.app_root {
		return {}, {}, engine_refuse(.Stale)
	}
	app := Engine_App{root = walk.root}
	if stapled {
		p := &r.input.authority.policy
		inventory, err := di.freeze_inventory(r.input.stage, p.app_layout, walk.members, walk.attributes)
		if err != .None do return {}, {}, engine_refuse(err)
		app.inventory = inventory
		app.subject, err = di.inventory_subject(r.input.stage, p.app_layout, &inventory)
		if err != .None do return {}, {}, engine_refuse(err)
	} else {
		app.inventory, app.subject, o = engine_signed_walk(r.input.stage, walk)
		if engine_bad(o) do return {}, {}, o
	}
	for member in app.inventory.members[:int(app.inventory.count)] {
		if member.kind != .Executable do continue
		bytes := walk.executables[member.role]
		if u64(len(bytes)) != member.length || dd.digest_bytes(bytes) != member.digest ||
		   !local.release_valid_image(bytes) {
			return {}, {}, engine_refuse(.Image)
		}
		app.roles[member.role] = member.digest
	}
	return app, walk.mount, engine_ok()
}

@(private)
engine_signature :: proc(r: ^Engine_Run, target: Tool_Target, app: Engine_App, mounted: bool) -> (di.Signature_Observation, Engine_Outcome) {
	if o := engine_current(r); engine_bad(o) do return {}, o
	path := r.input.paths.app
	app_path: [MAX_TOOL_PATH]u8
	if mounted {
		n := copy(app_path[:], r.attachment.mountpoint)
		n += copy(app_path[n:], "/" + dd.BUNDLE_NAME)
		path = string(app_path[:n])
	}
	code: di.Code_Target
	subject: dd.Digest
	switch target {
	case .Storage: code, subject = .Storage, app.roles[.Storage]
	case .CLI: code, subject = .CLI, app.roles[.CLI]
	case .Main: code, subject = .Main, app.roles[.App]
	case .App: code, subject = .Outer, app.subject
	case .DMG: code, subject, path = .Image, r.image.digest, r.input.paths.dmg
	case .Invalid: return {}, engine_refuse(.Invalid)
	}
	observation, o := r.fx.signature(r.fx.data, r.boundary, target, path, r.attachment)
	if engine_bad(o) do return {}, o
	p := &r.input.authority.policy
	s := observation.signature
	object := r.image.id if target == .DMG else app.root
	if observation.object != object || s.target != code || s.subject == {} || s.subject != subject || s.signer != p.signer ||
	   s.team != p.team || s.leaf != p.leaf || s.trust != p.trust || s.timestamp != .Passed ||
	   s.identifier != p.identifiers[code] || s.entitlements != p.entitlements[code] ||
	   s.effective != .Empty || (target != .DMG && !s.hardened) {
		return {}, engine_refuse(.Identity)
	}
	return s, engine_ok()
}
