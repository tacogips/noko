package x

import "core:crypto/hash"
import "core:crypto/hmac"
import "core:mem"
import "core:time"
import journal "../intentstore"
import soc "../soceffects"
import transport "../transport"
import "spec"

@(private)
Media_Recovery_File :: struct #packed {
	path: [spec.MAX_PATH_BYTES]u8,
	path_length: u16le,
	length: u64le,
	digest, identity: soc.Digest,
}

@(private)
Media_Recovery_Step :: struct #packed {
	ordinal: u32le,
	before, after: u64le,
}

@(private)
Media_Recovery_Record :: struct #packed {
	magic: [8]u8,
	intent: soc.Intent_ID,
	shape, rights, generation, resource, action, operands: soc.Digest,
	phase_count, file_count, step_count: u16le,
	phases: [MEDIA_MAX_PHASES]soc.Phase,
	files: [spec.MAX_ATTACHMENTS]Media_Recovery_File,
	steps: [spec.MAX_ATTACHMENTS]Media_Recovery_Step,
	tag: soc.Digest,
}

@(private)
MEDIA_RECOVERY_MAGIC :: [8]u8{'X','M','E','D','I','A',1,0}

@(private)
media_recovery_bytes :: proc(record: ^Media_Recovery_Record) -> []u8 {
	return (cast(^[size_of(Media_Recovery_Record)]u8)record)[:]
}

@(private)
media_recovery_tag :: proc(record: ^Media_Recovery_Record, key: ^soc.Digest) -> soc.Digest {
	h: hmac.Context
	hmac.init(&h, .SHA256, key[:])
	hmac.update(&h, media_recovery_bytes(record)[:offset_of(Media_Recovery_Record, tag)])
	out: soc.Digest
	hmac.final(&h, out[:])
	return out
}

@(private)
media_recovery_shape :: proc(cmd: Command, a: mem.Allocator) -> (soc.Digest, bool) {
	o := cmd.operands
	projection, valid := write_projection_digest(o)
	if !valid {return {}, false}
	h: hash.Context
	digest_init(&h, "noko.x.media.recovery-input.v1")
	frame_number(&h, u64(cmd.id))
	frame(&h, cmd.account)
	frame(&h, cmd.target)
	frame_number(&h, u64(cmd.origin))
	frame_number(&h, u64(cmd.credential))
	frame_number(&h, u64(o.timeout_ms))
	frame(&h, o.correlation)
	frame_bytes(&h, projection[:])
	for parameter in spec.get(o.id).parameters {
		entry := spec.value(&o, parameter.name)
		frame_number(&h, u64(entry != nil))
		if entry == nil {continue}
		if file, present := entry.(spec.File_Ref); present {
			frame(&h, file.path)
			frame_number(&h, file.length)
			frame_bytes(&h, file.sha256[:])
		} else {
			buf := buffer_start(spec.MAX_DOCUMENT, a)
			write_value(&buf, entry)
			if buf.failed {return {}, false}
			frame(&h, buffer_text(&buf))
		}
	}
	for &item in o.attachments {
		frame_number(&h, u64(item.kind))
		frame(&h, item.ref.path)
		frame_number(&h, item.ref.length)
		frame_bytes(&h, item.ref.sha256[:])
		alt, set := item.alt.?
		frame_number(&h, u64(set))
		if set {frame(&h, alt)}
	}
	return finish(&h), true
}

@(private)
media_recovery_save :: proc(op: ^Operation, command: Command, ctx: ^soc.Context,
                             plan: ^soc.Plan, id: soc.Intent_ID) -> bool {
	if command.operands.attachments == nil {return true}
	if ctx.key == nil || !authorize(op, {point = .Preview, access = op.main_access}) ||
	   len(plan.phases) > MEDIA_MAX_PHASES || len(plan.files) > spec.MAX_ATTACHMENTS ||
	   len(plan.processing) > spec.MAX_ATTACHMENTS {return false}
	shape, valid := media_recovery_shape(command, op.allocator)
	if !valid {return false}
	record := Media_Recovery_Record{magic = MEDIA_RECOVERY_MAGIC, intent = id, shape = shape,
		resource = plan.resource, action = plan.action, operands = plan.operands, rights = plan.access.rights,
		generation = plan.access.generation, phase_count = u16le(len(plan.phases)),
		file_count = u16le(len(plan.files)), step_count = u16le(len(plan.processing))}
	copy(record.phases[:], plan.phases)
	for ref, i in plan.files {
		if len(ref.path) > len(record.files[i].path) {return false}
		record.files[i].path_length = u16le(len(ref.path))
		copy(record.files[i].path[:], ref.path)
		record.files[i].length, record.files[i].digest, record.files[i].identity = u64le(ref.length), ref.digest, ref.identity
	}
	for step, i in plan.processing {
		row, ready := media_phase(&op.media.state, step.ordinal)
		if !ready || row.kind != .Finalize {return false}
		record.steps[i] = {u32le(step.ordinal), u64le(row.before), u64le(row.after)}
	}
	record.tag = media_recovery_tag(&record, ctx.key)
	intent := id
	leaf := digest_nonce_name(".noko-x-media-recovery-", intent[:])
	return journal.create_once(ctx.dir, cstring(&leaf[0]), media_recovery_bytes(&record)) == .Durable
}

@(private)
media_recovery_plan :: proc(op: ^Operation, ctx: ^soc.Context) -> (soc.Plan, soc.Category) {
	if ctx.key == nil || ctx.key^ == {} || !authorize(op, {point = .Reconcile, access = op.main_access}) {
		return {}, .Denied
	}
	id := op.command.approval.id
	leaf := digest_nonce_name(".noko-x-media-recovery-", id[:])
	record, err := new(Media_Recovery_Record, op.allocator)
	if err != nil {return {}, .Unsent}
	if !journal.read(ctx.dir, cstring(&leaf[0]), media_recovery_bytes(record)) ||
	   record.magic != MEDIA_RECOVERY_MAGIC || record.intent != id ||
	   record.rights != op.main_access.rights || record.generation != op.main_access.generation ||
	   !digest_digest_equal(media_recovery_tag(record, ctx.key), record.tag) {return {}, .Denied}
	shape, valid := media_recovery_shape(op.command, op.allocator)
	if !valid || shape != record.shape {return {}, .Denied}
	m := op.media
	state := &m.state
	phase_count, file_count, step_count := int(record.phase_count), int(record.file_count), int(record.step_count)
	if phase_count < 1 || phase_count > MEDIA_MAX_PHASES || file_count != len(op.command.operands.attachments) ||
	   file_count < 1 || file_count > spec.MAX_ATTACHMENTS || step_count != file_count {return {}, .Invalid}
	status_right := spec.secondary_right(.Media_Status)
	status: Media_Binding
	for binding in m.access[:m.count] {
		if binding.access.operation == status_right.id {status = binding; break}
	}
	if !media_binding_valid(status, status_right) {return {}, .Denied}
	dm := writer_dm(op.command.id)
	legacy := !dm && op.command.credential == .OAuth1
	host := soc.X_LEGACY_UPLOAD_HOST if legacy else authority(op.command.origin)
	limits := transport.default_limits()
	limits.body = WRITER_REPLY_BYTES
	state.api, state.dm, state.legacy, state.prefix = authority(op.command.origin), dm, legacy, authorization_prefix(op)
	state.count, state.file_count = phase_count, file_count
	state.options = {related = m.access[:m.count], limits = limits}
	for &file, i in record.files[:file_count] {
		size := int(file.path_length)
		if size == 0 || size > len(file.path) {return {}, .Denied}
		path := string(file.path[:size])
		state.refs[i] = {path, u64(file.length), file.digest, file.identity}
		state.files[i].ref.path = op.command.operands.attachments[i].ref.path
		m.coordinates[i] = state.files[i].ref.path
	}
	for step, i in record.steps[:step_count] {
		ordinal := u32(step.ordinal)
		if ordinal == 0 || ordinal > u32(phase_count) {return {}, .Denied}
		row := &state.rows[ordinal-1]
		row^ = {kind = .Finalize, authority = host, before = u64(step.before), after = u64(step.after)}
		m.steps[i] = {ordinal, status.access, host, m.polls, time.Second, (60 if dm else 5)*time.Second}
	}
	return {access = op.main_access, resource = record.resource, action = record.action, operands = record.operands,
		phases = record.phases[:phase_count], files = state.refs[:file_count], x_file_coordinates = m.coordinates[:file_count], user = op, match = invocation_media_match,
		materialize_prefix = invocation_media_prefix, processing = m.steps[:step_count],
		build_check = invocation_media_build_check, match_check = invocation_media_match_check,
		check_delay = invocation_media_delay}, .Complete
}
