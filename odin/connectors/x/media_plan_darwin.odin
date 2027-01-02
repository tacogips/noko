package x

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import auth "../auth"
import secret "../secret"
import soc "../soceffects"
import "spec"

Media_Phase_Kind :: enum u8 {Invalid, Standalone, Initialize, Append, Finalize, Metadata, Publish, Status}

Media_Phase :: struct {
	kind: Media_Phase_Kind,
	right: spec.Right,
	access: soc.Access,
	authority: string,
	file: u8,
	init_ordinal: u32, // one-based source of the provider upload ID
	segment: u64,
	region: soc.Region,
	before, after: u64, // cumulative file bytes, excluding multipart framing
	request_limit: u64,
}

Media_Binding :: struct {
	access: soc.Access,
	request_limit: u64,
}

// The host supplies revalidated bindings for the exact rights/aliases and
// verified principal. Neither an operand nor a related flag is a binding.
Media_Authorize_Wire :: #type proc(user: rawptr, phase: Media_Phase, wire: soc.Wire,
                                    a: mem.Allocator) -> (secret.Secret, bool)
Media_Publish_Wire :: #type proc(o: spec.Operands, authority, actor: string, media_ids: []string,
                                 a: mem.Allocator) -> (soc.Wire, bool)
Media_Publish_Match :: #type proc(o: spec.Operands, response: ^soc.Response,
                                  a: mem.Allocator) -> (soc.Receipt, string)

Media_Options :: struct {
	main: Media_Binding,
	// Ordered as spec.rights_for. Main access commits the complete bound
	// rights and generations, including independent status and file access.
	related: []Media_Binding,
	files: File_Rights,
	actor: string,
	limits: soc.Wire_Limits,
	user: rawptr,
	credential: Media_Authorize_Wire,
	publish: Media_Publish_Wire,
	match_publish: Media_Publish_Match,
}

@(private)
Media_File :: struct {
	ref: spec.File_Ref,
	name, mime, category, alt, boundary: string,
}

Media_Operation :: struct {
	// Private storage. This owner and the borrowed command/bindings stay
	// at stable addresses until media_close. Use one owner per invocation.
	arena: mem.Dynamic_Arena,
	owned: bool,
	allocator: mem.Allocator,
	operands: spec.Operands,
	options: Media_Options,
	api, prefix: string,
	legacy, dm: bool,
	refs: [spec.MAX_ATTACHMENTS]soc.File_Ref,
	files: [spec.MAX_ATTACHMENTS]Media_File,
	pins: [spec.MAX_ATTACHMENTS]soc.Checked_File,
	pinned: [spec.MAX_ATTACHMENTS]^soc.Checked_File,
	rows: [MEDIA_MAX_PHASES]Media_Phase,
	recipes: [MEDIA_MAX_PHASES]soc.Phase,
	count, file_count: int,
	standalone: soc.Wire,
	publish_target: string,
	projected: string,
}

media_close :: proc(state: ^Media_Operation) -> bool {
	if state == nil || !state.owned {return true}
	ok := true
	for &pin in state.pins {if !soc.file_close(&pin) {ok = false}}
	mem.dynamic_arena_destroy(&state.arena)
	state^ = {}
	return ok
}

media_projected :: proc(state: ^Media_Operation) -> string {
	return state.projected if state != nil else ""
}

media_phase :: proc(state: ^Media_Operation, ordinal: u32) -> (Media_Phase, bool) {
	if state == nil || ordinal == 0 || ordinal > u32(state.count) {return {}, false}
	return state.rows[ordinal-1], true
}

// The shared plan uses root-relative paths. Reauthorize every matching
// absolute coordinate when paths within distinct roots share a spelling.
media_file_paths :: proc(state: ^Media_Operation, relative: string,
                         out: ^[spec.MAX_ATTACHMENTS]string) -> int {
	if state == nil || out == nil || relative == "" {return 0}
	count := 0
	for ref, i in state.refs[:state.file_count] {
		if ref.path == relative {
			out[count] = state.files[i].ref.path
			count += 1
		}
	}
	return count
}

// Admit the historical explicitly empty owner list and payload selection
// on append while the pure inventory still keeps its original flat schema.
media_operands_valid :: proc(input: spec.Operands) -> bool {
	o, selected := write_flat(input)
	if !selected {return false}
	if o.id == .upload_media {
		slot := spec.parameter_index(o.id, "additionalOwners")
		if owners, supplied := spec.value(&o, "additionalOwners").([]string); supplied && len(owners) == 0 {
			args := spec.values_of(o.args)
			args[slot] = nil
			if _, upload := o.args.(spec.Upload_Arguments); !upload {return false}
			o.args = spec.arguments(o.id, args)
		}
	}
	if o.id == .append_media_upload || o.id == .append_chat_media_upload {
		if int(o.select_fields.count) > len(o.select_fields.fields) {return false}
		selection: spec.Selection
		payload := false
		for field, i in o.select_fields.fields {
			if i >= int(o.select_fields.count) {
				if field != "" {return false}
				continue
			}
			if field == "payload" {
				if payload {return false}
				payload = true
				continue
			}
			selection.fields[selection.count] = field
			selection.count += 1
		}
		if payload && selection.count == 0 {
			selection.fields[0], selection.count = "ok", 1
		}
		o.select_fields = selection
	}
	mode, valid := spec.effective(&o)
	return valid && mode == .Upload
}

@(private)
media_binding_valid :: proc(binding: Media_Binding, right: spec.Right) -> bool {
	acc := binding.access
	return right.id != 0 && acc.family == .X && acc.operation == right.id &&
	       acc.owner != {} && acc.rights != {} && acc.generation != {}
}

@(private)
media_right_binding :: proc(state: ^Media_Operation, right: spec.Right) -> (Media_Binding, bool) {
	if right == spec.operation_right(state.operands.id) {return state.options.main, true}
	for binding in state.options.related {
		if binding.access.operation == right.id {return binding, true}
	}
	return {}, false
}

@(private)
media_rights_valid :: proc(cmd: Command, options: Media_Options) -> bool {
	primary := spec.operation_right(cmd.id)
	if cmd.primary != primary || !auth.valid_name(cmd.account) || !media_binding_valid(options.main, primary) ||
	   !spec.digits(options.actor, 19) || (cmd.target != "" && cmd.target != options.actor) {return false}
	if cmd.operands.attachments == nil {
		return len(cmd.related) == 0 && len(options.related) == 0 && cmd.reader_account == ""
	}
	o := cmd.operands
	needs, ok := spec.rights_for(&o)
	if !ok || len(cmd.related) != int(needs.count) || len(options.related) != int(needs.count) ||
	   !auth.valid_name(cmd.reader_account) || cmd.reader_account == cmd.account {return false}
	for right, i in needs.related[:needs.count] {
		if !media_binding_valid(options.related[i], right) {return false}
		alias := cmd.reader_account if right == spec.secondary_right(.Media_Status) else cmd.account
		matches := 0
		for grant in cmd.related {
			legacy_upload := cmd.credential == .OAuth1 && !dm_result(cmd.id) && right != spec.secondary_right(.Media_Status)
			if grant.right == right && (grant.account == alias || legacy_upload && auth.valid_name(grant.account)) {matches += 1}
		}
		if matches != 1 {return false}
	}
	return true
}

@(private)
media_file_kind :: proc(kind: spec.Attachment_Kind, dm, legacy: bool) -> (u64, string) {
	switch kind {
	case .Image: return 5_000_000, "TweetImage" if legacy else ("dm_image" if dm else "tweet_image")
	case .GIF: return 15_000_000, "TweetGif" if legacy else ("dm_gif" if dm else "tweet_gif")
	case .Video: return MEDIA_MAX_ATTACHMENT_BYTES, "TweetVideo" if legacy else ("dm_video" if dm else "tweet_video")
	case .Invalid: return 0, ""
	}
	return 0, ""
}

@(private)
media_add :: proc(state: ^Media_Operation, row: Media_Phase) -> bool {
	if state.count >= MEDIA_MAX_PHASES {return false}
	binding, ok := media_right_binding(state, row.right)
	if !ok {return false}
	row := row
	row.access, row.request_limit = binding.access, binding.request_limit
	state.rows[state.count] = row
	state.count += 1
	return true
}

@(private)
media_add_file :: proc(state: ^Media_Operation, i: int, prior: u64) -> bool {
	f := state.files[i]
	ordinal := u32(state.count + 1)
	host := MEDIA_UPLOAD_AUTHORITY if state.legacy else state.api
	row := Media_Phase{.Initialize, spec.secondary_right(.Media_Initialize), {}, host, u8(i), ordinal,
		0, {}, prior, prior, 0}
	if !media_add(state, row) {return false}
	row.kind, row.right = .Append, spec.operation_right(.append_media_upload)
	for segment := u64(0); ; segment += 1 {
		region, valid := media_region(f.ref.length, segment, state.legacy)
		if !valid {break}
		row.segment, row.region = segment, region
		row.before = prior + region.offset // prior + length checked by prepare
		ack, ok := media_acknowledge(f.ref.length, prior, region, region.offset + region.length, true, state.legacy)
		if !ok {return false}
		row.after = ack
		if !media_add(state, row) {return false}
	}
	row.kind, row.right = .Finalize, spec.operation_right(.finalize_media_upload)
	row.segment, row.region, row.before = 0, {}, row.after
	if !media_add(state, row) {return false}
	if f.alt != "" && !state.dm {
		row.kind, row.right = .Metadata, spec.operation_right(.create_media_metadata)
		if !media_add(state, row) {return false}
	}
	return true
}

@(private)
media_operands_seal :: proc(state: ^Media_Operation, a: mem.Allocator) -> (soc.Digest, bool) {
	h: hash.Context
	digest_init(&h, "noko.x.media.operands.v1")
	o := &state.operands
	frame_number(&h, u64(o.id))
	frame(&h, state.api)
	frame(&h, state.prefix)
	frame(&h, state.options.actor)
	frame_number(&h, u64(o.timeout_ms))
	frame(&h, o.correlation)
	frame_number(&h, u64(o.select_fields.count))
	for selection in o.select_fields.fields[:o.select_fields.count] {frame(&h, selection)}
	if o.projection.fields != nil {
		projection, ok := write_projection_digest(o^)
		if !ok {return {}, false}
		frame_bytes(&h, projection[:])
	}
	for param in spec.get(o.id).parameters {
		v := spec.value(o, param.name)
		if v == nil || param.kind == .File {frame_number(&h, 0); continue}
		b := buffer_start(8*spec.MAX_DOCUMENT, a)
		write_value(&b, v)
		if b.failed {return {}, false}
		frame_number(&h, 1)
		frame(&h, buffer_text(&b))
	}
	for f, i in state.files[:state.file_count] {
		ref := state.refs[i]
		frame(&h, f.ref.path)
		frame(&h, f.mime)
		frame(&h, f.category)
		frame(&h, f.alt)
		frame(&h, f.boundary)
		frame_number(&h, f.ref.length)
		frame_bytes(&h, ref.digest[:])
		frame_bytes(&h, ref.identity[:])
	}
	for &binding in state.options.related {
		frame_number(&h, u64(binding.access.operation))
		frame_bytes(&h, binding.access.owner[:])
		frame_bytes(&h, binding.access.rights[:])
		frame_bytes(&h, binding.access.generation[:])
		frame_number(&h, binding.request_limit)
	}
	// Use the shared wire encoding to commit response and transport limits.
	wire := soc.Wire{method = .POST, authority = state.api, target = "/", limits = state.options.limits}
	limits, ok := soc.wire_digest(&wire)
	if !ok {return {}, false}
	frame_bytes(&h, limits[:])
	return finish(&h), true
}

@(private)
media_recipe :: proc(row: Media_Phase, ordinal: u32, operands: soc.Digest, dm: bool) -> soc.Phase {
	h: hash.Context
	digest_init(&h, "noko.x.media.reply.v1")
	frame_number(&h, u64(row.kind))
	frame_number(&h, u64(ordinal))
	frame_number(&h, row.after)
	reply := finish(&h)
	digest_init(&h, "noko.x.media.recipe.v1")
	sealed := operands
	frame_bytes(&h, sealed[:])
	frame_number(&h, u64(row.kind))
	frame_number(&h, u64(ordinal))
	frame_number(&h, u64(row.right.id))
	frame(&h, row.authority)
	frame_number(&h, u64(row.file))
	frame_number(&h, u64(row.init_ordinal))
	frame_number(&h, row.segment)
	frame_number(&h, row.region.offset)
	frame_number(&h, row.region.length)
	frame_number(&h, row.before)
	frame_number(&h, row.after)
	frame_number(&h, row.request_limit)
	if row.kind == .Finalize {
		frame_number(&h, u64(MEDIA_MAX_POLLS))
		frame_number(&h, media_poll_delay(dm, max(u64)))
	}
	return {mode = .From_Predecessor, wire = finish(&h), reply = reply}
}

@(private)
media_action :: proc(state: ^Media_Operation) -> (soc.Digest, soc.Digest) {
	o := &state.operands
	h: hash.Context
	digest_init(&h, "noko.x.media.resource.v1")
	frame_number(&h, u64(o.id))
	if o.id == .append_media_upload || o.id == .append_chat_media_upload {
		frame(&h, param_text(o, "mediaId" if o.id == .append_media_upload else "id"))
		frame(&h, param_text(o, "conversationId"))
	} else {
		for key in ([?]string{"replyToPostId", "quotedPostId", "participantId", "conversationId"}) {
			frame(&h, param_text(o, key))
		}
		if ids, present := spec.value(o, "participantIds").([]string); present {
			for id in ids {frame(&h, id)}
		}
	}
	resource := finish(&h)
	digest_init(&h, "noko.x.media.action.v1")
	frame_bytes(&h, resource[:])
	if o.id == .append_media_upload || o.id == .append_chat_media_upload {
		frame_number(&h, param_number(o, "segmentIndex", 0))
	} else {
		frame(&h, o.correlation)
		// Selection, limit, file identity and policy generations can change
		// independently of the logical mutation and cannot open another slot.
		if o.correlation == "" {
			frame(&h, param_text(o, "text"))
			for file in state.files[:state.file_count] {frame(&h, file.ref.path)}
			if o.id == .upload_media {
				// A new standalone upload may deliberately change bytes or
				// upload parameters. The segment fence applies only to APPEND.
				frame_bytes(&h, state.files[0].ref.sha256[:])
				frame(&h, param_text(o, "mediaCategory"))
				frame(&h, param_text(o, "mediaType"))
				if shared, exists := spec.value(o, "shared").(bool); exists {
					frame_number(&h, 1 if shared else 2)
				} else {frame_number(&h, 0)}
				if owners, exists := spec.value(o, "additionalOwners").([]string); exists {
					frame_number(&h, u64(len(owners)) + 1)
					for owner in owners {frame(&h, owner)}
				} else {frame_number(&h, 0)}
			}
		}
	}
	return resource, finish(&h)
}

@(private)
media_boundary :: proc(ref: spec.File_Ref, ordinal: int, a: mem.Allocator) -> (string, bool) {
	h: hash.Context
	digest_init(&h, "noko.x.media.boundary.v1")
	digest := ref.sha256
	frame_bytes(&h, digest[:])
	frame(&h, ref.path)
	frame_number(&h, u64(ordinal))
	hex: [64]u8
	digest_hex(finish(&h), &hex)
	boundary, err := strings.concatenate({"noko-", string(hex[:])}, a)
	return boundary, err == nil
}

@(private)
media_prepare_files :: proc(state: ^Media_Operation, ctx: ^soc.Context, cmd: Command) -> (u64, soc.Category) {
	options := state.options
	attached := cmd.operands.attachments
	state.file_count = len(attached) if attached != nil else 1
	if len(cmd.read_grants) != state.file_count || len(options.files.read) != state.file_count ||
	   len(options.files.create) != 0 {return 0, .Denied}
	// Check the complete ordered grant list and lexical coordinates before I/O.
	for i in 0..<state.file_count {
		f := &state.files[i]
		if attached == nil {
			f.ref, _ = spec.value(&state.operands, "filePath").(spec.File_Ref)
		} else {
			f.ref = attached[i].ref
			f.alt = attached[i].alt.? or_else ""
		}
		if f.ref.path != cmd.read_grants[i] || f.ref.path != options.files.read[i] {return 0, .Denied}
		_, _, anchored := media_resolve_file(options.files.roots, f.ref.path)
		if !anchored {return 0, .Denied}
		name, safe := media_basename(f.ref.path)
		if !safe {return 0, .Invalid}
		f.name = name
	}
	total: u64
	for i in 0..<state.file_count {
		f := &state.files[i]
		limit := u64(spec.MAX_FILE_BYTES)
		f.mime = media_mime(f.ref.path, attached != nil)
		if attached != nil {
			limit, f.category = media_file_kind(attached[i].kind, state.dm, state.legacy)
			if f.mime == "application/octet-stream" {return 0, .Invalid}
		} else if override := param_text(&state.operands, "mediaType"); override != "" {
			if !media_type_valid(override) {return 0, .Invalid}
			f.mime = override
		}
		ref, result := media_pin_file(ctx, options.main.access, options.files.roots,
			f.ref, limit, &state.pins[i], state.allocator)
		if result != .Complete {return 0, result}
		for previous in state.refs[:i] {
			if ref.identity == previous.identity {return 0, .Invalid}
		}
		state.refs[i], state.pinned[i] = ref, &state.pins[i]
		boundary, ok := media_boundary(f.ref, i, state.allocator)
		if !ok || !media_boundary_clear(ctx, &state.pins[i], boundary, state.allocator) {return 0, .Unsent}
		f.boundary = boundary
		if attached != nil && (f.ref.length > MEDIA_MAX_ATTACHMENT_BYTES ||
		   total > MEDIA_MAX_ATTACHMENT_BYTES - f.ref.length || !media_add_file(state, i, total)) {return 0, .Invalid}
		total += f.ref.length
	}
	return total, .Complete
}

// Returns the same ordered plan and seals at issue, binding and apply.
// For attached plans install the shared authenticated-prefix callback before
// issue/execute. A nil legacy materializer prevents accidental v1 issuance.
media_prepare :: proc(state: ^Media_Operation, ctx: ^soc.Context, cmd: Command,
                      options: Media_Options, inputs: Plan_Inputs, preview: soc.Digest,
                      a: mem.Allocator) -> (soc.Plan, soc.Category) {
	if state == nil || state.owned {return {}, .Invalid}
	plan, result := media_prepare_owned(state, ctx, cmd, options, inputs, preview, a)
	if result != .Complete && !media_close(state) {return {}, .Unsent}
	return plan, result
}

@(private)
media_prepare_owned :: proc(state: ^Media_Operation, ctx: ^soc.Context, cmd: Command,
                            options: Media_Options, inputs: Plan_Inputs, preview: soc.Digest,
                            a: mem.Allocator) -> (soc.Plan, soc.Category) {
	if ctx == nil || (cmd.verb != .Plan && cmd.verb != .Apply) ||
	   cmd.id != cmd.operands.id || !media_operands_valid(cmd.operands) {return {}, .Invalid}
	attached := cmd.operands.attachments != nil
	if attached && inputs.previous != {} {return {}, .Denied}
	if cmd.origin != .X && cmd.origin != .Twitter {return {}, .Denied}
	if (!attached && cmd.origin != .X) ||
	   (cmd.credential != .Bearer && (!attached || cmd.credential != .OAuth1)) ||
	   !media_rights_valid(cmd, options) || options.credential == nil ||
	   (attached && (options.publish == nil || options.match_publish == nil)) {return {}, .Denied}
	state^ = {}
	mem.dynamic_arena_init(&state.arena, a, a)
	state.owned, state.allocator = true, mem.dynamic_arena_allocator(&state.arena)
	state.operands, state.options = cmd.operands, options
	state.api, state.dm = authority(cmd.origin), dm_result(cmd.id)
	state.legacy = attached && !state.dm && cmd.credential == .OAuth1
	state.prefix = "OAuth " if cmd.credential == .OAuth1 else "Bearer "
	total, result := media_prepare_files(state, ctx, cmd)
	if result != .Complete {return {}, result}
	if len(inputs.files) != 0 {
		if len(inputs.files) != state.file_count {return {}, .Denied}
		for ref, i in inputs.files {
			actual := state.refs[i]
			if (ref.path != actual.path && ref.path != state.files[i].ref.path) ||
			   ref.length != actual.length || ref.digest != actual.digest || ref.identity != actual.identity {
				return {}, .Unsent
			}
		}
	}
	if attached {
		target := buffer_start(soc.MAX_TARGET, state.allocator)
		target_path(&target, spec.get(cmd.id), &state.operands, options.actor)
		if target.failed {return {}, .Invalid}
		state.publish_target = buffer_text(&target)
		if !media_add(state, {kind = .Publish, right = cmd.primary, authority = state.api,
			before = total, after = total}) {return {}, .Invalid}
	} else {
		if !media_add(state, {kind = .Standalone, right = cmd.primary, authority = state.api,
			segment = param_number(&state.operands, "segmentIndex", 0), region = {0, total}, after = total}) {
			return {}, .Invalid
		}
	}
	operands, ok := media_operands_seal(state, state.allocator)
	if !ok {return {}, .Unsent}
	for row, i in state.rows[:state.count] {
		state.recipes[i] = media_recipe(row, u32(i+1), operands, state.dm)
		if !media_preflight_wire(state, row, i, a) {return {}, .Invalid}
	}
	resource, action := media_action(state)
	return {access = options.main.access, resource = resource, action = action, operands = operands, preview = preview,
		previous = inputs.previous, phases = state.recipes[:state.count], files = state.refs[:state.file_count],
		pinned = state.pinned[:state.file_count], user = state, materialize = nil if attached else media_materialize_single,
		match = media_match}, .Complete
}
