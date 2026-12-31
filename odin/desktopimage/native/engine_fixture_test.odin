#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:mem"

ENGINE_TEST_ASSET :: "noko-app-1.2.3-rc.1+offline-darwin-arm64.dmg"
ENGINE_TEST_MACH :: [27]u32le{
	0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
	0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
	0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
	0x1d, 16, 104, 4,
	1,
}
Engine_Test_Fault :: enum { None, Source, Copy_Drift, Reused_ID, Notary_Unknown, Wrong_Mount, Detach, Occupied, Lost_Move, Child }
Engine_Test_Replaced :: enum { Parent, Root, Image, Checksum, Manifest }
Engine_Test :: struct {
	tools: Fixture,
	input: Engine_Input,
	authority: di.Manifest_Authority,
	source_expected: local.Release_Source_Expected,
	source: local.Release_Source,
	stage_code, signed_code: [dd.Role][27]u32le,
	members: [di.MAX_FINAL_MEMBERS]di.Inventory_Member,
	step, cancel_at: di.Effect,
	mount_fence_at: di.Effect,
	mount_effect_executed: bool,
	mount_effect_checks: int,
	outer_sign_failure, cleanup_failure: Engine_Outcome,
	now: u64,
	fault: Engine_Test_Fault,
	replace_at: di.Effect,
	replaced: Engine_Test_Replaced,
	consumed: [Engine_Operation]bool,
	produced: Engine_Produced,
	verified: Engine_Verified,
	approval: Engine_Approval,
	moved: Engine_Moved,
	candidate, copy: Engine_Set,
	checksum: [256]u8,
	manifest: [16 * 1024]u8,
	cask: [2048]u8,
	image_rev: int,
	stapled, mounted, consumed_receipt: bool,
	invocation: u8,
	trace: [96]Tool_Intent,
	trace_count, moves, cleanups: int,
	cleanup_request: Engine_Cleanup_Request,
	cleanup_was_mounted: bool,
}

engine_test_init :: proc(f: ^Engine_Test, allocator: mem.Allocator) {
	f.tools = fixture()
	f.now = 100
	version := f.tools.authority.version
	f.authority = {
		request = {
			namespace = .Fixture, request = f.tools.authority.request_digest, attempt = f.tools.authority.attempt,
			build = {{0 = 1}, {0 = 11}}, bundle = {{0 = 2}, {0 = 12}},
			stage_tree = {0 = 13}, policy = f.tools.authority.policy_digest,
			revision = "0123456789012345678901234567890123456789",
			version = version, target = dd.TARGET, build_number = 1,
		},
		policy = {
			digest = f.tools.authority.policy_digest, leaf = f.tools.policy.signing.leaf,
			trust = .Developer_ID_Application, domains = .None, signer = FIXTURE_SELECTOR, team = f.tools.policy.signing.team,
			identifiers = { .Storage = f.tools.policy.storage_id, .CLI = f.tools.policy.cli_id,
				.Main = dd.BUNDLE_ID, .Outer = dd.BUNDLE_ID, .Image = "org.fixture.image", },
			entitlements = { .Storage = {0 = 21}, .CLI = {0 = 21}, .Main = {0 = 21}, .Outer = {0 = 21}, .Image = {0 = 21}, },
			app_layout = {ticket = .Separate_File}, image_layout = .Embedded,
		},
	}
	r := f.authority.request
	f.source.build, f.source.bundle, f.source.target = r.build, r.bundle, r.target
	copy(f.source.revision[:], r.revision)
	f.source.description = {
		build_digest = r.build.digest, version = version, build_number = r.build_number,
		tree_digest = r.stage_tree,
	}
	f.source_expected = {
		workspace = {id = {9, 110}}, metadata_owner = {id = {9, 111}},
		build = r.build, bundle = r.bundle, tree = r.stage_tree,
		version = version, revision = r.revision, target = r.target, build_number = r.build_number,
	}
	for role in dd.Role {
		f.stage_code[role] = ENGINE_TEST_MACH
		f.stage_code[role][26] = u32le(1 + u32(role))
		f.signed_code[role] = f.stage_code[role]
		f.signed_code[role][26] = u32le(11 + u32(role))
	}
	layout := ENGINE_SIGNED_LAYOUT
	for i in 1 ..= dd.BUNDLE_MEMBER_COUNT {
		entry := layout[i]
		kind: dd.Member_Kind
		bytes: []u8
		#partial switch entry.kind {
		case .Directory: kind = .Directory
		case .Executable:
			kind, bytes = .Executable, mem.slice_to_bytes(f.stage_code[entry.role][:])
		case .Plist: kind, bytes = .Plist, transmute([]u8)string("synthetic plist")
		case .Icon: kind, bytes = .Icon, transmute([]u8)string("synthetic icon")
		}
		digest := dd.digest_bytes(bytes) if len(bytes) != 0 else dd.Digest{}
		f.source.description.members[i-1] = {entry.path, kind, entry.role, entry.mode, u64(len(bytes)), digest}
		f.source.files[i-1] = bytes
	}
	f.input = {
		grant = {
			operation = .Produce, namespace = .Fixture, caller = {0 = 9}, run = {0 = 8}, nonce = {0 = 1},
			attempt = r.attempt, request = r.request, policy = r.policy,
			workspace = f.source_expected.workspace.id, metadata_owner = f.source_expected.metadata_owner.id,
			parent = {9, 112}, network = f.tools.authority.network, deadline = 900,
		},
		authority = &f.authority, stage = &f.source.description, source = &f.source_expected, policy = &f.tools.policy,
		signing_text = FIXTURE_SIGNING, paths = f.tools.paths, asset = ENGINE_TEST_ASSET, allocator = allocator,
	}
	f.candidate = {parent = f.input.grant.parent, root = {9, 113}}
}

engine_test_consume :: proc(data: rawptr, g: Engine_Grant) -> Engine_Outcome {
	f := cast(^Engine_Test)data
	if g != f.input.grant || f.consumed[g.operation] do return engine_refuse(.Authority)
	f.consumed[g.operation] = true
	return engine_ok()
}

engine_test_current :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	f := cast(^Engine_Test)data
	f.step = b.step
	if b.step == f.cancel_at do return {}, 0, engine_refuse(.Cancelled)
	if !f.consumed[b.grant.operation] || b.grant != f.input.grant do return {}, 0, engine_refuse(.Authority)
	if b.step == f.mount_fence_at && f.mount_effect_executed {
		f.mount_effect_checks += 1
		// Let the tool's own post-exit fence and measurement fence pass.
		if f.mount_effect_checks == 3 do return {}, 0, {.Failed, .IO, .None}
	}
	return b.grant, f.now, engine_ok()
}

engine_test_measure :: proc(data: rawptr, _: Engine_Boundary, k: Engine_Measure_Kind, _: string) -> (Engine_File, Engine_Outcome) {
	f := cast(^Engine_Test)data
	if k == .Archive do return {{9, 120}, 10, {0 = 60}}, engine_ok()
	if f.image_rev == 0 do return {}, engine_refuse(.IO)
	id := dd.Root_ID{9, 121}
	if f.input.grant.operation == .Handoff do id.inode = 221
	return {id, u64(100+f.image_rev), {0 = u8(60+f.image_rev)}}, engine_ok()
}

engine_test_preflight :: proc(data: rawptr, b: Engine_Boundary, request: Engine_Tool_Request) -> (Tool_Preflight, Engine_Outcome) {
	f := cast(^Engine_Test)data
	f.invocation += 1
	paths, intent := request.paths, request.intent
	subject: Named_Pin
	#partial switch intent.action {
	case .Submit, .Attach:
		kind := Engine_Measure_Kind.Archive if intent.target == .App else Engine_Measure_Kind.Image
		file, _ := engine_test_measure(f, b, kind, "")
		subject = {(paths.zip if intent.target == .App else paths.dmg), file.id, file.digest}
	}
	pre := fixture_preflight(&f.tools, tool_for(intent), f.invocation, subject)
	pre.now = f.now
	if intent.action == .Attach {
		f.tools.mount.image = subject
	}
	if intent.mounted || intent.action == .Detach {
		pre.current_mount = f.tools.mount
	}
	return pre, engine_ok()
}

engine_test_execute :: proc(data: rawptr, b: Engine_Boundary, inv: ^Tool_Invocation) -> (Tool_Execution, Tool_Observation, Engine_Outcome) {
	f := cast(^Engine_Test)data
	f.trace[f.trace_count] = inv.intent
	f.trace_count += 1
	words, count := tool_argv(inv)
	if count < 2 || words[0] != inv.executable.path do return {}, {}, engine_refuse(.Invalid)
	if b.step == .Sign_Outer && f.outer_sign_failure != {} {
		execution := fixture_exec(&f.tools, inv, "")
		execution.state = .Not_Started
		return execution, {}, f.outer_sign_failure
	}
	o: Tool_Observation
	response := ""
	#partial switch inv.intent.action {
	case .Sign:
		if inv.intent.target == .DMG do f.image_rev = 2
	case .Staple:
		if inv.intent.target == .DMG { f.image_rev = 3 } else { f.stapled = true }
	case .Submit:
		response = FAKE_APP_JSON
		if inv.intent.target == .DMG && f.fault != .Reused_ID do response = FAKE_DMG_JSON
		o.submission = {before = inv.subject, after = inv.subject}
		if f.fault == .Notary_Unknown {
			execution := fixture_exec(&f.tools, inv, response)
			execution.state, execution.reaped = .Unknown, false
			return execution, o, {.Failed, .Timeout, .IO}
		}
	case .Create_Image:
		f.image_rev = 1
	case .Attach:
		response = FAKE_ATTACH_XML
		f.mounted = true
		if b.step == f.mount_fence_at do f.mount_effect_executed = true
		o.mount = f.tools.mount
		f.cleanup_request.attachment, _ = interpret_attachment(inv, transmute([]u8)response, o.mount)
	case .Detach:
		if f.fault != .Detach {
			f.mounted = false
			if b.step == f.mount_fence_at do f.mount_effect_executed = true
			o.detach = {inv.attachment, inv.attachment.mountpoint_id, true, true}
		}
	case:
		if inv.intent.mounted do o.mount = f.tools.mount
	}
	execution := fixture_exec(&f.tools, inv, response)
	execution.started, execution.finished = f.now + 1, f.now + 2
	f.now = execution.finished
	return execution, o, engine_ok()
}

engine_test_walk :: proc(data: rawptr, _: Engine_Boundary, _: string, a: Attachment) -> (Engine_Walk, Engine_Outcome) {
	f := cast(^Engine_Test)data
	w := Engine_Walk{root = {9, 150}, only_noko_app = true, seal_valid = true, signed_subject = {0 = 70}}
	if a != {} {
		w.mount = f.tools.mount
		w.root = {a.mounted_root.device, 5}
		if f.fault == .Wrong_Mount do w.mount.device_id.inode += 1
	}
	for role in dd.Role do w.executables[role] = mem.slice_to_bytes(f.signed_code[role][:])
	at := 0
	for entry, i in ENGINE_SIGNED_LAYOUT {
		m := entry
		#partial switch m.kind {
		case .Executable:
			bytes := w.executables[m.role]
			m.length, m.digest = u64(len(bytes)), dd.digest_bytes(bytes)
		case .Plist, .Icon:
			part := f.source.description.members[i-1]
			m.length, m.digest = part.length, part.digest
		case .Seal:
			m.length, m.digest = 4, {0 = 71}
		}
		f.members[at] = m
		at += 1
		if f.stapled && m.path == "Contents" {
			f.members[at] = {di.APP_TICKET_FILE, .Ticket, .App, 0o644, 4, {0 = 72}}
			at += 1
		}
	}
	w.members = f.members[:at]
	return w, engine_ok()
}

engine_test_signature :: proc(data: rawptr, b: Engine_Boundary, target: Tool_Target, path: string, a: Attachment) -> (Engine_Code_Observation, Engine_Outcome) {
	f := cast(^Engine_Test)data
	p := f.authority.policy
	code: di.Code_Target
	subject: dd.Digest
	object := dd.Root_ID{9, 150} if a == (Attachment{}) else dd.Root_ID{a.mounted_root.device, 5}
	switch target {
	case .DMG:
		code = .Image
		file, _ := engine_test_measure(f, b, .Image, path)
		subject, object = file.digest, file.id
	case .App:
		code, subject = .Outer, {0 = 70}
		if f.stapled {
			w, _ := engine_test_walk(f, b, path, a)
			i, _ := di.freeze_inventory(f.input.stage, p.app_layout, w.members, w.attributes)
			subject, _ = di.inventory_subject(f.input.stage, p.app_layout, &i)
		}
	case .Main, .CLI, .Storage:
		code = .Main if target == .Main else (.CLI if target == .CLI else .Storage)
		role := dd.Role.App if target == .Main else (.CLI if target == .CLI else .Storage)
		subject = dd.digest_bytes(mem.slice_to_bytes(f.signed_code[role][:]))
	case .Invalid: return {}, engine_refuse(.Invalid)
	}
	return {object, {
		target = code, signer = p.signer, team = p.team, identifier = p.identifiers[code],
		leaf = p.leaf, entitlements = p.entitlements[code], subject = subject,
		trust = p.trust, effective = .Empty, timestamp = .Passed, hardened = target != .DMG,
	}}, engine_ok()
}

engine_test_effects :: proc(f: ^Engine_Test) -> Engine_Effects {
	return {
		data = f, consume = engine_test_consume, current = engine_test_current,
		validate_produced = proc(d: rawptr, p: Engine_Produced) -> Engine_Outcome {
			return engine_ok() if (cast(^Engine_Test)d).produced == p else engine_refuse(.Authority)
		},
		validate_verified = proc(d: rawptr, v: Engine_Verified) -> Engine_Outcome {
			return engine_ok() if (cast(^Engine_Test)d).verified == v else engine_refuse(.Authority)
		},
		validate_approval = proc(d: rawptr, a: Engine_Approval) -> Engine_Outcome {
			return engine_ok() if (cast(^Engine_Test)d).approval == a else engine_refuse(.Authority)
		},
		read_source = proc(d: rawptr, _: Engine_Boundary, _: ^local.Release_Source_Expected) -> (^local.Release_Source, Engine_Outcome) {
			f := cast(^Engine_Test)d
			if f.fault == .Source do return nil, engine_refuse(.Pin)
			return &f.source, engine_ok()
		},
		copy_source = proc(_: rawptr, _: Engine_Boundary, _: ^local.Release_Source) -> Engine_Outcome { return engine_ok() },
		walk_stage_copy = proc(d: rawptr, _: Engine_Boundary) -> (Engine_Stage_Copy, Engine_Outcome) {
			f := cast(^Engine_Test)d
			return {{9, 150}, f.source.description.members, f.source.files}, engine_ok()
		},
		keychain = proc(d: rawptr, _: Engine_Boundary) -> (Keychain_Observation, Engine_Outcome) {
			return (cast(^Engine_Test)d).tools.keychain, engine_ok()
		},
		preflight = engine_test_preflight, execute = engine_test_execute, measure = engine_test_measure,
		walk_app = engine_test_walk, signature = engine_test_signature,
		write_record = proc(d: rawptr, _: Engine_Boundary, k: Engine_Record_Kind, bytes: []u8) -> Engine_Outcome {
			f := cast(^Engine_Test)d
			dst: []u8
			part: ^Engine_File
			id: dd.Root_ID
			switch k {
			case .Checksum: dst, part, id = f.checksum[:], &f.candidate.checksum, {9, 122}
			case .Manifest: dst, part, id = f.manifest[:], &f.candidate.manifest, {9, 123}
			case .Cask:
				dst, part, id = f.cask[:], &f.copy.cask, {9, 224}
				f.copy.casks_dir = {9, 225}
			case .Invalid: return engine_refuse(.Invalid)
			}
			if copy(dst, bytes) != len(bytes) do return engine_refuse(.Bounds)
			part^ = {id, u64(len(bytes)), dd.digest_bytes(bytes)}
			return engine_ok()
		},
		read_set = proc(d: rawptr, b: Engine_Boundary, at: Engine_Files_At) -> (Engine_Records, Engine_Outcome) {
			f := cast(^Engine_Test)d
			set := f.candidate if at == .Candidate else f.copy
			if b.step == f.replace_at {
				// Return a distinct same-volume identity while preserving the file bytes.
				switch f.replaced {
				case .Parent:   set.parent.inode += 1000
				case .Root:     set.root.inode += 1000
				case .Image:    set.image.id.inode += 1000
				case .Checksum: set.checksum.id.inode += 1000
				case .Manifest: set.manifest.id.inode += 1000
				}
			}
			return {set, f.checksum[:int(set.checksum.size)], f.manifest[:int(set.manifest.size)], f.cask[:int(set.cask.size)]}, engine_ok()
		},
		close_candidate = proc(d: rawptr, b: Engine_Boundary) -> Engine_Outcome {
			f := cast(^Engine_Test)d
			f.candidate.image, _ = engine_test_measure(f, b, .Image, "")
			return engine_ok()
		},
		copy_candidate = proc(d: rawptr, _: Engine_Boundary, s: Engine_Set) -> Engine_Outcome {
			f := cast(^Engine_Test)d
			f.copy = s
			f.copy.parent, f.copy.root = f.input.grant.parent, {9, 213}
			f.copy.image.id, f.copy.checksum.id, f.copy.manifest.id = {9, 221}, {9, 222}, {9, 223}
			if f.fault == .Copy_Drift do f.copy.image.digest[0] += 1
			return engine_ok()
		},
		seal = proc(_: rawptr, _: Engine_Boundary, _: Engine_Set) -> Engine_Outcome { return engine_ok() },
		move_exclusive = proc(d: rawptr, _: Engine_Boundary, _: Engine_Set, _: di.Manifest_Destination) -> (di.Destination, Engine_Outcome) {
			f := cast(^Engine_Test)d
			if f.fault == .Occupied do return .Occupied, engine_refuse(.Busy)
			f.moves += 1
			if f.fault == .Lost_Move do return .Unknown, {.Unknown, .IO, .None}
			return .Moved, engine_ok()
		},
		sync_parent = proc(_: rawptr, _: Engine_Boundary, _: Engine_Set) -> Engine_Outcome { return engine_ok() },
		cleanup = proc(d: rawptr, c: Engine_Cleanup_Request) -> Engine_Outcome {
			f := cast(^Engine_Test)d
			f.cleanups += 1
			f.cleanup_request = c
			f.cleanup_was_mounted = f.mounted
			if f.cleanup_failure != {} do return f.cleanup_failure
			if c.attachment != {} do f.mounted = false
			return engine_ok()
		},
	}
}

engine_test_launcher :: proc(f: ^Engine_Test) -> Engine_Launcher {
	return {
		data = f, current = engine_test_current,
		validate_moved = proc(d: rawptr, m: Engine_Moved) -> Engine_Outcome {
			return engine_ok() if (cast(^Engine_Test)d).moved == m else engine_refuse(.Authority)
		},
		waited = proc(d: rawptr, m: Engine_Moved) -> (Engine_Child_Exit, Engine_Outcome) {
			f := cast(^Engine_Test)d
			return {{0 = 100}, m.grant.nonce, f.fault != .Child, true, true}, engine_ok()
		},
		reinspect = proc(d: rawptr, m: Engine_Moved) -> (Engine_Records, Engine_Outcome) {
			return engine_test_effects(cast(^Engine_Test)d).read_set(d, {m.grant, .Launcher_Reinspect}, .Durable)
		},
		reserve_receipt = proc(d: rawptr, _: Engine_Moved, _: Engine_Child_Exit) -> Engine_Outcome {
			f := cast(^Engine_Test)d
			if f.consumed_receipt do return engine_refuse(.Authority)
			f.consumed_receipt = true
			return engine_ok()
		},
	}
}
