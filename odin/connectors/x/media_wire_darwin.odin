package x

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode"
import secret "../secret"
import soc "../soceffects"
import "spec"

MEDIA_UPLOAD_AUTHORITY :: "upload.twitter.com"
MEDIA_LEGACY_UPLOAD_PATH :: "/1.1/media/upload.json"

@(private)
media_basename :: proc(path: string) -> (string, bool) {
	name := path[strings.last_index_byte(path, '/')+1:]
	if !spec.clean(name, 255) || strings.contains_any(name, "\"\\") {return "", false}
	for r in name {if unicode.is_control(r) {return "", false}}
	return name, true
}

@(private)
media_mime :: proc(path: string, attached: bool) -> string {
	base := path[strings.last_index_byte(path, '/')+1:]
	end := strings.last_index_byte(base, '.')
	if end < 0 {return "application/octet-stream"}
	ext := base[end+1:]
	for pair in ([?][2]string{
		{"png", "image/png"}, {"jpg", "image/jpeg"}, {"jpeg", "image/jpeg"},
		{"webp", "image/webp"},
	}) {
		if strings.equal_fold(ext, pair[0]) {return pair[1]}
	}
	if attached {
		for pair in ([?][2]string{
			{"gif", "image/gif"}, {"mp4", "video/mp4"}, {"mov", "video/quicktime"}, {"webm", "video/webm"},
		}) {
			if strings.equal_fold(ext, pair[0]) {return pair[1]}
		}
	} else {
		for pair in ([?][2]string{
			{"pjpeg", "image/jpeg"}, {"bmp", "image/bmp"}, {"tif", "image/tiff"}, {"tiff", "image/tiff"},
			{"srt", "application/x-subrip"}, {"vtt", "text/vtt"},
		}) {
			if strings.equal_fold(ext, pair[0]) {return pair[1]}
		}
	}
	return "application/octet-stream"
}

@(private)
media_type_valid :: proc(value: string) -> bool {
	slashes := 0
	if !spec.clean(value, 255) || !strings.contains(value, "/") {return false}
	for c in transmute([]u8)value {
		if c == '/' {slashes += 1; continue}
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
		     c == '.' || c == '-' || c == '+' || c == '_') {return false}
	}
	return slashes == 1 && value[0] != '/' && value[len(value)-1] != '/'
}

@(private)
media_form_part :: proc(b: ^Buffer, boundary, name, value: string) {
	if !spec.clean(value, 32*1024) && value != "" {b.failed = true; return}
	if strings.contains(value, boundary) {b.failed = true; return}
	put(b, "--")
	put(b, boundary)
	put(b, "\r\nContent-Disposition: form-data; name=\"")
	put(b, name)
	put(b, "\"\r\n\r\n")
	put(b, value)
	put(b, "\r\n")
}

@(private)
media_number :: proc(buf: []u8, number: u64) -> string {
	text, _ := strconv.write_uint(buf, number, 10)
	return text
}

@(private)
media_region_wire :: proc(wire: ^soc.Wire, prefix: ^Buffer, boundary, filename, mime: string,
                          pin: ^soc.Checked_File, region: soc.Region, max_request: u64,
                          a: mem.Allocator) -> bool {
	if pin == nil || !pin.open || region.offset >= pin.length || region.length == 0 ||
	   region.length > pin.length - region.offset || !media_type_valid(mime) ||
	   strings.contains(filename, boundary) || strings.contains(mime, boundary) {return false}
	put(prefix, "--")
	put(prefix, boundary)
	put(prefix, "\r\nContent-Disposition: form-data; name=\"media\"; filename=\"")
	put(prefix, filename)
	put(prefix, "\"\r\nContent-Type: ")
	put(prefix, mime)
	put(prefix, "\r\n\r\n")
	suffix, suffix_err := strings.concatenate({"\r\n--", boundary, "--\r\n"}, a)
	content_type, type_err := strings.concatenate({"multipart/form-data; boundary=", boundary}, a)
	headers, head_err := make([]soc.Field, 1, a)
	if prefix.failed || suffix_err != nil || type_err != nil || head_err != nil {return false}
	framing := u64(len(buffer_text(prefix))) + u64(len(suffix))
	if framing > max_request || region.length > max_request - framing {return false}
	headers[0] = {"Content-Type", content_type}
	wire.headers = headers
	wire.file, wire.region = pin, region
	wire.prefix, wire.suffix = transmute([]u8)buffer_text(prefix), transmute([]u8)suffix
	return true
}

@(private)
MEDIA_FORM_HEADERS := [?]soc.Field{{"Content-Type", "application/x-www-form-urlencoded"}}

@(private)
media_upload_wire :: proc(state: ^Media_Operation, row: Media_Phase, id: string, a: mem.Allocator) -> (soc.Wire, bool) {
	o := &state.operands
	i := int(row.file)
	f := &state.files[i]
	wire := soc.Wire{method = .POST, authority = row.authority, correlation = id, limits = state.options.limits,
		credential = soc.Credential{row.authority, "Authorization", state.prefix, nil}}
	b := buffer_start(64*1024, a)
	number: [24]u8
	if row.kind == .Standalone {
		target := buffer_start(soc.MAX_TARGET, a)
		target_path(&target, spec.get(o.id), o, "")
		if target.failed {return {}, false}
		wire.target = buffer_text(&target)
		if o.id == .upload_media {
			media_form_part(&b, f.boundary, "media_category", param_text(o, "mediaCategory"))
			if mime := param_text(o, "mediaType"); mime != "" {
				media_form_part(&b, f.boundary, "media_type", mime)
			}
			if shared, present := spec.value(o, "shared").(bool); present {
				media_form_part(&b, f.boundary, "shared", "true" if shared else "false")
			}
			if owners, present := spec.value(o, "additionalOwners").([]string); present {
				joined, err := strings.join(owners, ",", a)
				if err != nil {return {}, false}
				media_form_part(&b, f.boundary, "additional_owners", joined)
			}
		} else {
			if o.id == .append_chat_media_upload {
				media_form_part(&b, f.boundary, "conversation_id", param_text(o, "conversationId"))
				media_form_part(&b, f.boundary, "media_hash_key", param_text(o, "mediaHashKey"))
			}
			media_form_part(&b, f.boundary, "segment_index", media_number(number[:], row.segment))
		}
		ok := media_region_wire(&wire, &b, f.boundary, f.name, f.mime, &state.pins[i],
			row.region, row.request_limit, a)
		return wire, ok
	}
	if state.legacy {
		wire.target = MEDIA_LEGACY_UPLOAD_PATH
		#partial switch row.kind {
		case .Initialize: wire.x_upload = .Initialize
		case .Append: wire.x_upload = .Append
		case .Finalize: wire.x_upload = .Finalize
		case .Metadata: wire.x_upload = .Metadata
		case: return {}, false
		}
	}
	#partial switch row.kind {
	case .Initialize:
		if state.legacy {
			put(&b, "command=INIT&total_bytes=")
			put(&b, media_number(number[:], f.ref.length))
			put(&b, "&media_type=")
			escaped(&b, f.mime)
			put(&b, "&media_category=")
			put(&b, f.category)
			wire.headers = MEDIA_FORM_HEADERS[:]
		} else {
			wire.target = "/2/media/upload/initialize"
			wire.headers = JSON_HEADERS[:]
			put(&b, "{\"media_type\":")
			quoted(&b, f.mime)
			property(&b, "total_bytes", f.ref.length)
			property(&b, "media_category", f.category)
			put(&b, "}")
		}
	case .Append, .Finalize:
		if !state.legacy {
			suffix := "/append" if row.kind == .Append else "/finalize"
			target, err := strings.concatenate({"/2/media/upload/", id, suffix}, a)
			if err != nil {return {}, false}
			wire.target = target
		}
		if row.kind == .Append {
			if state.legacy {
				media_form_part(&b, f.boundary, "command", "APPEND")
				media_form_part(&b, f.boundary, "media_id", id)
			}
			media_form_part(&b, f.boundary, "segment_index", media_number(number[:], row.segment))
			ok := media_region_wire(&wire, &b, f.boundary, "media", f.mime, &state.pins[i],
				row.region, row.request_limit, a)
			return wire, ok
		}
		if state.legacy {
			wire.headers = MEDIA_FORM_HEADERS[:]
			put(&b, "command=FINALIZE&media_id=")
			put(&b, id)
		}
	case .Metadata:
		wire.headers = JSON_HEADERS[:]
		if state.legacy {
			wire.target = "/1.1/media/metadata/create.json"
			put(&b, "{\"media_id\":")
			quoted(&b, id)
			put(&b, ",\"alt_text\":{\"text\":")
			quoted(&b, f.alt)
			put(&b, "}}")
		} else {
			wire.target = "/2/media/metadata"
			put(&b, "{\"id\":")
			quoted(&b, id)
			put(&b, ",\"metadata\":{\"alt_text\":{\"text\":")
			quoted(&b, f.alt)
			put(&b, "}}}")
		}
	case: return {}, false
	}
	if b.failed || u64(len(buffer_text(&b))) > row.request_limit {return {}, false}
	wire.body = transmute([]u8)buffer_text(&b)
	return wire, true
}

@(private)
media_standalone_correlation :: proc(o: ^spec.Operands) -> string {
	#partial switch o.id {
	case .append_media_upload: return param_text(o, "mediaId")
	case .append_chat_media_upload: return param_text(o, "id")
	}
	return ""
}

@(private)
media_publish_wire :: proc(state: ^Media_Operation, row: Media_Phase, ids: []string,
                           a: mem.Allocator) -> (soc.Wire, bool) {
	wire, built := state.options.publish(state.operands, state.api, state.options.actor, ids, a)
	if !built || wire.method != .POST || wire.authority != state.api || wire.target != state.publish_target ||
	   wire.file != nil || wire.sealed_target != nil || wire.correlation != "" ||
	   wire.streamed || wire.transient_attempts != 0 || len(wire.body) == 0 ||
	   u64(len(wire.body)) > row.request_limit {return {}, false}
	wire.credential = soc.Credential{state.api, "Authorization", state.prefix, nil}
	wire.limits = state.options.limits
	_, ok := soc.wire_digest(&wire)
	return wire, ok
}

@(private)
media_preflight_wire :: proc(state: ^Media_Operation, row: Media_Phase, index: int,
                             a: mem.Allocator) -> bool {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, a, a)
	defer mem.dynamic_arena_destroy(&scratch)
	at := mem.dynamic_arena_allocator(&scratch)
	wire: soc.Wire
	ok: bool
	switch row.kind {
	case .Standalone:
		wire, ok = media_upload_wire(state, row, media_standalone_correlation(&state.operands), state.allocator)
	case .Initialize:
		wire, ok = media_upload_wire(state, row, "", at)
	case .Append, .Finalize, .Metadata:
		// The longest admissible uint64 is a size probe, never a provider ID.
		wire, ok = media_upload_wire(state, row, "18446744073709551615", at)
	case .Publish:
		ids := [spec.MAX_ATTACHMENTS]string{"18446744073709551615", "18446744073709551614",
		                                    "18446744073709551613", "18446744073709551612"}
		wire, ok = media_publish_wire(state, row, ids[:state.file_count], at)
	case .Invalid, .Status:
		return false
	}
	if !ok {return false}
	seal, valid := soc.wire_digest(&wire)
	if !valid {return false}
	if row.kind == .Standalone || row.kind == .Initialize {
		state.recipes[index].mode, state.recipes[index].wire = .Exact, seal
		if row.kind == .Standalone {state.standalone = wire}
	}
	return true
}

@(private)
media_wire_credential :: proc(state: ^Media_Operation, row: Media_Phase, input: soc.Wire,
                              a: mem.Allocator) -> (soc.Wire, bool) {
	if state.options.credential == nil {return {}, false}
	token, allowed := state.options.credential(state.options.user, row, input, a)
	// Only the credential value may change. The host hook is expected to
	// inspect the wire and return a fresh lease/signature for this exact route.
	credential, present := input.credential.?
	if !allowed || !present || token == nil {return {}, false}
	credential.value = token
	wire := input
	wire.credential = credential
	return wire, true
}

@(private)
media_materialize_single :: proc(user: rawptr, ordinal: u32, recipe: soc.Phase, predecessor: ^soc.Outcome,
                                  a: mem.Allocator) -> (soc.Wire, bool) {
	state := cast(^Media_Operation)user
	if state == nil || state.count != 1 || predecessor == nil || predecessor.confirmed != 0 ||
	   predecessor.acknowledged != 0 {return {}, false}
	return media_materialize_prefix(state, ordinal, recipe, nil, a)
}

// The shared executor alone supplies prefix, in authenticated ordinal order,
// as a synchronous borrow. Never call from an argument, fixture ID, or saved
// payload. The verified INIT correlations are the only source of upload IDs.
media_materialize_prefix :: proc(state: ^Media_Operation, ordinal: u32, recipe: soc.Phase,
                                  prefix: []soc.Outcome, a: mem.Allocator) -> (soc.Wire, bool) {
	row, ok := media_phase(state, ordinal)
	if !ok || recipe != state.recipes[ordinal-1] || len(prefix) != int(ordinal)-1 {return {}, false}
	if row.kind == .Standalone {return media_wire_credential(state, row, state.standalone, a)}
	ids: [spec.MAX_ATTACHMENTS]string
	intent: soc.Intent_ID
	for &outcome, i in prefix {
		if i == 0 {intent = outcome.intent}
		prior := state.rows[i]
		if intent == {} || outcome.intent != intent || outcome.phase != u32(i+1) ||
		   outcome.confirmed != outcome.phase || outcome.acknowledged != prior.after ||
		   outcome.category != .Complete || !outcome.durable || outcome.evidence == {} {return {}, false}
		id, valid := media_outcome_id(&outcome)
		if !valid {return {}, false}
		file := int(prior.file)
		if prior.kind == .Initialize {
			for other in ids[:file] {if other == id {return {}, false}}
			ids[file] = id
		} else if ids[file] != id {return {}, false}
	}
	wire: soc.Wire
	built: bool
	if row.kind == .Publish {
		for id in ids[:state.file_count] {if id == "" {return {}, false}}
		wire, built = media_publish_wire(state, row, ids[:state.file_count], a)
	} else {
		id := ids[row.file]
		if row.kind != .Initialize && (row.init_ordinal == 0 || row.init_ordinal >= ordinal || id == "") {return {}, false}
		wire, built = media_upload_wire(state, row, id, a)
	}
	if !built {return {}, false}
	return media_wire_credential(state, row, wire, a)
}

@(private)
media_payload_private :: proc(node: soc.JSON_Node, protected: string) -> bool {
	if node.kind == .String && strings.contains(node.text, protected) {return false}
	for item, i in node.items {
		if node.kind == .Object {
			key := node.keys[i]
			if strings.equal_fold(key, "media_hash_key") || strings.equal_fold(key, "mediaHashKey") ||
			   strings.contains(key, protected) {return false}
		}
		if !media_payload_private(item, protected) {return false}
	}
	return true
}

@(private)
media_standalone_projection :: proc(o: ^spec.Operands, root: soc.JSON_Node, id: string,
                                     a: mem.Allocator) -> (string, bool) {
	data, _ := soc.json_member(root, "data")
	key, has_key := soc.json_member(data, "media_key")
	top, has_top := soc.json_member(root, "media_key")
	if has_top {
		if has_key && (top.kind != key.kind || top.text != key.text) {return "", false}
		key, has_key = top, true
	}
	if has_key && (key.kind != .String || !spec.clean(key.text, 512)) {return "", false}
	protected := param_text(o, "mediaHashKey")
	if protected != "" && ((id != "" && strings.contains(id, protected)) ||
	   (has_key && strings.contains(key.text, protected))) {return "", false}
	out := buffer_start(spec.MAX_JSON_BYTES, a)
	write_graph_reply_start(&out, o)
	sep := ""
	picks, count := write_picks(o)
	for pick in picks[:count] {
		field := pick.field
		switch field {
		case "id": if id == "" {continue}
		case "mediaKey": if !has_key {continue}
		case "payload":
			if protected != "" && !media_payload_private(root, protected) {return "", false}
		case "ok":
		case: return "", false
		}
		put(&out, sep)
		sep = ","
		quoted(&out, pick.key)
		put(&out, ":")
		switch field {
		case "id": quoted(&out, id)
		case "mediaKey": quoted(&out, key.text)
		case "payload": write_node(&out, root)
		case "ok": put(&out, "true")
		}
	}
	write_graph_reply_end(&out, o)
	return buffer_text(&out), !out.failed
}

@(private)
media_save_projection :: proc(state: ^Media_Operation, projection: string) -> bool {
	if len(projection) == 0 || len(projection) > spec.MAX_JSON_BYTES || state.projected != "" {return false}
	text, err := strings.clone(projection, state.allocator)
	if err != nil {return false}
	state.projected = text
	return true
}

@(private)
media_match :: proc(user: rawptr, ordinal: u32, recipe: soc.Phase, wire: ^soc.Wire, reply: ^soc.Response,
                     a: mem.Allocator) -> soc.Receipt {
	state := cast(^Media_Operation)user
	row, ok := media_phase(state, ordinal)
	if !ok || recipe != state.recipes[ordinal-1] || wire == nil || wire.authority != row.authority ||
	   wire.method != .POST {return {}}
	sealed, valid := soc.wire_digest(wire)
	if !valid || (recipe.mode == .Exact && sealed != recipe.wire) {return {}}
	if row.kind == .Publish {
		if wire.target != state.publish_target {return {}}
		receipt, projection := state.options.match_publish(state.operands, reply, a)
		if receipt.category == .Complete {
			if !media_save_projection(state, projection) {return {}}
			receipt.acknowledged = row.after
		}
		return receipt
	}
	root, decoded := media_response_root(reply, a)
	if !decoded {return {}}
	id, consistent := media_provider_id(root, state.legacy, row.kind == .Standalone)
	if !consistent || (wire.correlation != "" && id != "" && id != wire.correlation) {return {}}
	if row.kind == .Append || (row.kind == .Standalone && state.operands.id != .upload_media) {
		if !media_echo_number(root, "segment_index", row.segment) {return {}}
	}
	if row.kind == .Initialize || row.kind == .Finalize {
		if !media_echo_number(root, "total_bytes", state.files[row.file].ref.length) {return {}}
	}
	category := soc.Category.Complete
	switch row.kind {
	case .Initialize:
		if id == "" {return {}}
	case .Append:
		if wire.file != &state.pins[row.file] || wire.region != row.region || !media_valid_id(wire.correlation) {return {}}
	case .Finalize:
		if !media_valid_id(wire.correlation) {return {}}
		processing := media_processing_object(root, state.dm, false)
		switch processing.state {
		case .Invalid: return {}
		case .Waiting: category = .Pending
		case .Ready:
		case .Failed: category = .Rejected
		}
	case .Metadata:
		if !media_valid_id(wire.correlation) {return {}}
	case .Standalone:
		if credential, present := wire.credential.?; present && credential.value != nil {
			if token := secret.expose(credential.value); token != "" && !media_payload_private(root, token) {
				return {}
			}
		}
		projection, projected := media_standalone_projection(&state.operands, root, id, a)
		if !projected || !media_save_projection(state, projection) {return {}}
	case .Invalid, .Publish, .Status:
		return {}
	}
	if wire.correlation != "" {id = wire.correlation}
	return {category = category, correlation = id, evidence = media_evidence(reply), acknowledged = row.after}
}
