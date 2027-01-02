package youtube

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import auth "../auth"
import store "../intentstore"
import secret "../secret"
import fx "../soceffects"
import sa "../socialauth"
import transport "../transport"
import "spec"

@(private)
Session :: struct {
	url: secret.Secret,
	session_digest: fx.Digest,
	file: fx.Checked_File,
	ref: fx.File_Ref,
	credential: fx.Credential,
	initial: fx.Wire,
	phase_count: u32,
}

@(private)
secret_close :: proc(session: ^Session) {
	secret.destroy(&session.url)
}

@(private)
text_member :: proc(node: fx.JSON_Node, key: string) -> string {
	value, found := fx.json_member(node, key)
	return value.text if found && value.kind == .String else ""
}

@(private)
member_node :: proc(node: fx.JSON_Node, key: string) -> fx.JSON_Node {
	value, _ := fx.json_member(node, key)
	return value
}

@(private)
preflight :: proc(call: ^Call, allocator: mem.Allocator) -> (fx.Digest, bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	body, err := make([]byte, 256 * 1024, a)
	if err != nil {return {}, false}
	channel := spec.channel_of(call.cmd.operands)
	for binding in 0..=1 {
		n, result := read(call, binding, .Channels, {{"part", "id"}, {"mine", "true"}}, body, u64(len(body)), allocator)
		if result != .Complete {return {}, false}
		root, parsed := fx.decode_json(string(body[:n]), fx.json_bounds(len(body)), a)
		items := member_node(root, "items")
		if parsed != .Valid || items.kind != .Array || len(items.items) != 1 ||
		   text_member(items.items[0], "id") != channel || text_member(root, "nextPageToken") != "" {
			return {}, false
		}
	}
	if call.count == 2 {return commitment({"noko.youtube.channel.v1", channel}), true}
	video := spec.target_of(call.cmd.operands)
	n, result := read(call, 2, .Videos, {{"part", "snippet,status"}, {"id", video}}, body, u64(len(body)), allocator)
	if result != .Complete {return {}, false}
	root, parsed := fx.decode_json(string(body[:n]), fx.json_bounds(len(body)), a)
	items := member_node(root, "items")
	if parsed != .Valid || items.kind != .Array || len(items.items) != 1 ||
	   text_member(items.items[0], "id") != video ||
	   text_member(member_node(items.items[0], "snippet"), "channelId") != channel {
		return {}, false
	}
	privacy := text_member(member_node(items.items[0], "status"), "privacyStatus")
	if call.cmd.id == .Video_Privacy && privacy != "private" && privacy != "unlisted" && privacy != "public" {
		return {}, false
	}
	return commitment({"noko.youtube.video-state.v1", channel, video, privacy}), true
}

@(private)
initial_wire :: proc(call: ^Call, allocator: mem.Allocator) -> (fx.Wire, bool) {
	s := &call.session
	row := spec.get(call.cmd.id)
	wire := fx.Wire{method = .POST, authority = spec.ORIGIN, target = row.path,
		credential = s.credential, limits = transport.default_limits()}
	wire.limits.body = spec.RESPONSE_BYTES
	headers, err := make([]fx.Field, 3, allocator)
	if err != nil {return {}, false}
	encoded: json.Marshal_Error
	headers[0] = {"Content-Type", "application/json"}
	wire.headers = headers[:1]
	switch value in call.cmd.operands {
	case spec.Insert:
		wire.target = "/youtube/v3/subscriptions?part=snippet"
		wire.body, encoded = json.marshal(struct {
			snippet: struct {resourceId: struct {kind, channelId: string}},
		}{{{"youtube#channel", value.channel_id}}}, allocator = allocator)
	case spec.Delete:
		wire.method = .DELETE
		wire.headers = nil
		wire.correlation = value.subscription_id
		target, built := query_target(row.path, {{"id", value.subscription_id}}, allocator)
		if !built {return {}, false}
		wire.target = target
	case spec.Privacy:
		wire.method = .PUT
		wire.target = "/youtube/v3/videos?part=status"
		wire.correlation = value.video_id
		wire.body, encoded = json.marshal(struct {
			id: string, status: struct {privacyStatus: string},
		}{value.video_id, {value.privacy}}, allocator = allocator)
	case spec.Caption:
		wire.target = "/upload/youtube/v3/captions?uploadType=multipart&part=snippet"
		metadata, metadata_error := json.marshal(struct {
			snippet: struct {videoId, name, language: string},
		}{{value.video_id, value.name, value.language}}, allocator = allocator)
		if metadata_error != nil {return {}, false}
		hex: [64]byte
		encode_hex(hex[:], s.ref.digest[:])
		boundary_text: [70]byte
		n := copy(boundary_text[:], "noko-")
		n += copy(boundary_text[n:], hex[:])
		boundary := string(boundary_text[:n])
		content_type := fmt.aprintf("multipart/related; boundary=%s", boundary, allocator = allocator)
		prefix := fmt.aprintf("--%s\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n%s\r\n--%s\r\nContent-Type: %s\r\n\r\n",
			boundary, string(metadata), boundary, value.media_type, allocator = allocator)
		suffix := fmt.aprintf("\r\n--%s--\r\n", boundary, allocator = allocator)
		if content_type == "" || prefix == "" || suffix == "" {return {}, false}
		headers[0].value = content_type
		wire.prefix, wire.suffix = transmute([]byte)prefix, transmute([]byte)suffix
		wire.file, wire.region = &s.file, {0, s.ref.length}
	case spec.Upload:
		wire.target = "/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status"
		wire.body, encoded = json.marshal(struct {
			snippet: struct {title, description: string},
			status: struct {privacyStatus: string},
		}{{value.title, value.description}, {"private"}}, allocator = allocator)
		length := fmt.aprintf("%d", s.ref.length, allocator = allocator)
		if length == "" {return {}, false}
		headers[0].value = "application/json; charset=UTF-8"
		headers[1], headers[2] = {"X-Upload-Content-Length", length}, {"X-Upload-Content-Type", value.media_type}
		wire.headers = headers
	case spec.Query, spec.Collect: return {}, false
	}
	return wire, encoded == nil
}

@(private)
materialize :: proc(user: rawptr, ordinal: u32, recipe: fx.Phase, prior: ^fx.Outcome,
                     allocator: mem.Allocator) -> (fx.Wire, bool) {
	call := (^Call)(user)
	s := &call.session
	if ordinal == 1 {return s.initial, recipe.mode == .Exact}
	if call.cmd.id != .Video_Upload || recipe.mode != .From_Predecessor ||
	   s.url == nil || prior == nil || !prior.durable || prior.confirmed != ordinal-1 ||
	   prior.evidence != s.session_digest {return {}, false}
	value, ok := call.cmd.operands.(spec.Upload)
	if !ok {return {}, false}
	offset := u64(ordinal-2)*spec.CHUNK_BYTES
	region, valid := fx.upload_region(s.ref.length, offset, spec.CHUNK_BYTES)
	if !valid || prior.acknowledged != offset {return {}, false}
	headers, err := make([]fx.Field, 2, allocator)
	if err != nil {return {}, false}
	range := fmt.aprintf("bytes %d-%d/%d", offset, offset+region.length-1, s.ref.length, allocator = allocator)
	if range == "" {return {}, false}
	headers[0], headers[1] = {"Content-Type", value.media_type}, {"Content-Range", range}
	return {method = .PUT, authority = spec.ORIGIN, target = spec.get(.Video_Upload).path,
		sealed_target = s.url, headers = headers, file = &s.file, region = region,
		credential = s.credential, limits = s.initial.limits}, true
}

@(private)
session_query :: proc(text: string) -> bool {
	remaining := text
	has_id, has_protocol: bool
	for part in strings.split_iterator(&remaining, "&") {
		key, delimiter, value := strings.partition(part, "=")
		if delimiter == "" || value == "" || strings.contains(value, ";") {return false}
		switch key {
		case "upload_id":
			if has_id {return false}
			has_id = true
		case "upload_protocol":
			if has_protocol || value != "resumable" {return false}
			has_protocol = true
		case: return false
		}
	}
	return has_id
}

@(private)
match :: proc(user: rawptr, ordinal: u32, _: fx.Phase, wire: ^fx.Wire,
               reply: ^fx.Response, allocator: mem.Allocator) -> fx.Receipt {
	call := (^Call)(user)
	s := &call.session
	id := call.cmd.id
	evidence := commitment({"noko.youtube.reply.v1", string(reply.body)})
	if reply.status == 401 || reply.status == 403 {
		root, parsed := fx.decode_json(string(reply.body), fx.json_bounds(64*1024), allocator)
		code := member_node(member_node(root, "error"), "code")
		if parsed == .Valid && code.kind == .Number &&
		   (reply.status == 401 && code.text == "401" || reply.status == 403 && code.text == "403") {
			return {.Rejected, wire.correlation, evidence, 0}
		}
		return {}
	}
	if id == .Video_Upload && ordinal == 1 {
		location, count := transport.header_counted(reply, "Location")
		target, pinned := fx.upload_target(.YouTube, location, spec.get(id).path)
		if reply.status != 200 || count != 1 || !pinned || s.url != nil {return {}}
		query := target[len(spec.get(id).path)+1:]
		// The URL is a capability. Keep it only in the live call and
		// commit its fingerprint in the durable predecessor.
		if !session_query(query) {return {}}
		s.url, pinned = secret.make_secret(target)
		if !pinned {return {}}
		s.session_digest = commitment({"noko.youtube.session.v1", target})
		return {category = .Complete, evidence = s.session_digest}
	}
	if id == .Video_Upload && ordinal < s.phase_count {
		range, count := transport.header_counted(reply, "Range")
		acked, valid := fx.upload_ack(reply.status, range, count, wire.region, s.ref.length)
		location, locations := transport.header_counted(reply, "Location")
		if locations != 0 {
			target, same := fx.upload_target(.YouTube, location, spec.get(id).path)
			valid = valid && locations == 1 && same && target == secret.expose(s.url)
		}
		if !valid {return {}}
		return {category = .Complete, evidence = s.session_digest, acknowledged = acked}
	}
	if id == .Delete {
		if reply.status == 204 && len(reply.body) == 0 {return {.Complete, wire.correlation, evidence, 0}}
		return {}
	}
	if reply.status != 200 && reply.status != 201 {return {}}
	if id == .Video_Upload {
		if _, locations := transport.header_counted(reply, "Location"); locations != 0 {return {}}
	}
	root, decoded := fx.decode_json(string(reply.body), fx.json_bounds(int(wire.limits.body)), allocator)
	if decoded != .Valid || root.kind != .Object {return {}}
	resource := text_member(root, "id")
	if !spec.identifier(resource) {return {}}
	snippet := member_node(root, "snippet")
	privacy := text_member(member_node(root, "status"), "privacyStatus")
	switch value in call.cmd.operands {
	case spec.Insert:
		if text_member(snippet, "channelId") != value.expected_channel ||
		   text_member(member_node(snippet, "resourceId"), "channelId") != value.channel_id {return {}}
	case spec.Privacy:
		if resource != value.video_id || privacy != value.privacy {return {}}
	case spec.Caption:
		if text_member(snippet, "videoId") != value.video_id || text_member(snippet, "name") != value.name ||
		   text_member(snippet, "language") != value.language {return {}}
	case spec.Upload:
		if !spec.video_id(resource) || privacy != "private" ||
		   text_member(snippet, "channelId") != value.expected_channel ||
		   text_member(snippet, "title") != value.title {return {}}
		return {.Complete, resource, evidence, s.ref.length}
	case spec.Query, spec.Collect, spec.Delete: return {}
	}
	return {.Complete, resource, evidence, 0}
}

@(private)
approval_leaf :: proc(id: fx.Intent_ID) -> [48]u8 {
	leaf: [48]u8
	digits := "0123456789abcdef"
	n := copy(leaf[:], "yt-preview-")
	for b, i in id {
		leaf[n+2*i], leaf[n+2*i+1] = digits[b>>4], digits[b&15]
	}
	return leaf
}

@(private)
Preview_Record :: struct {
	issued: i64le,
	length: u64le,
	state, wire, digest, identity: fx.Digest,
}

@(private)
load_approval :: proc(call: ^Call) -> (fx.Approval, Preview_Record, bool) {
	r: fx.Approval
	record: Preview_Record
	if !decode_hex(call.cmd.intent, r.id[:]) || !decode_hex(call.cmd.confirm, r.confirm[:]) {
		return {}, {}, false
	}
	leaf := approval_leaf(r.id)
	if !store.read(call.ctx.dir, cstring(&leaf[0]), mem.ptr_to_bytes(&record)) ||
	   record.issued <= 0 || record.issued > i64le(max(i64)-fx.APPROVAL_SECONDS) ||
	   record.state == {} || record.wire == {} {return {}, {}, false}
	r.issued = i64(record.issued)
	r.expires = r.issued + fx.APPROVAL_SECONDS
	return r, record, true
}

@(private)
build_plan :: proc(call: ^Call, record: Preview_Record, preview: fx.Digest,
                   input: ^fx.File_Ref, allocator: mem.Allocator) -> (fx.Plan, bool) {
	s := &call.session
	o := call.cmd.operands
	f := spec.file_of(o)
	limit := spec.get(call.cmd.id).bounds.file
	length := u64(record.length)
	if f.path != "" {
		if length == 0 || length > limit || record.digest == {} || record.identity == {} ||
		   f.length != 0 && (f.length != length || f.sha256 != record.digest) {return {}, false}
		input^ = {f.path, length, record.digest, record.identity}
	} else if length != 0 || record.digest != {} || record.identity != {} {return {}, false}
	rows := 1
	if call.cmd.id == .Video_Upload {rows += int((length-1)/spec.CHUNK_BYTES+1)}
	s.phase_count = u32(rows)
	phases, err := make([]fx.Phase, rows, allocator)
	if err != nil {return {}, false}
	name := spec.get(call.cmd.id).name
	wire, state := record.wire, record.state
	phases[0] = {.Exact, false, wire, commitment({"noko.youtube.reply-shape.v1", name})}
	for i in 1..<rows {
		ordinal := u64le(i+1)
		phases[i] = {.From_Predecessor, false,
			commitment({"noko.youtube.region.v1", string(input.digest[:]), string(mem.ptr_to_bytes(&ordinal))}),
			commitment({"noko.youtube.range-reply.v1", string(mem.ptr_to_bytes(&ordinal))})}
	}
	target, channel := spec.target_of(o), spec.channel_of(o)
	resource := commitment({"noko.youtube.resource.v1", channel, target})
	action := commitment({"noko.youtube.action.v1", name, channel, target, call.cmd.correlation})
	payload: fx.Digest
	#partial switch typed in o {
	case spec.Privacy:
		action = commitment({"noko.youtube.visibility.v1", channel, target, typed.privacy})
		payload = commitment({typed.privacy})
	case spec.Caption:
		action = commitment({"noko.youtube.caption.v1", channel, target, typed.language, typed.name})
		payload = commitment({typed.language, typed.name, typed.media_type, typed.file.path})
	case spec.Upload:
		payload = commitment({typed.title, typed.description, typed.media_type, typed.file.path, typed.correlation})
	}
	plan := fx.Plan{access = call.access, resource = resource, action = action, preview = preview,
		operands = commitment({"noko.youtube.plan.v1", string(state[:]), string(wire[:]), string(payload[:])}),
		phases = phases, user = call, materialize = materialize, match = match}
	if length != 0 {plan.files = ([^]fx.File_Ref)(input)[:1]}
	return plan, true
}

@(private)
launch_record :: proc(call: ^Call, id: fx.Intent_ID, launch: fx.Digest) -> (fx.Digest, bool) {
	leaf := approval_leaf(id)
	copy(leaf[:], "yt-launch--")
	if launch != {} {
		local := launch
		state := store.create_once(call.ctx.dir, cstring(&leaf[0]), local[:])
		if state == .Durable {return local, true}
		if state != .Exists {return {}, false}
	}
	stored: fx.Digest
	ok := store.read(call.ctx.dir, cstring(&leaf[0]), stored[:])
	return stored, ok && stored != {} && (launch == {} || launch == stored)
}

@(private)
effect :: proc(call: ^Call, preview, launch: fx.Digest, out: []u8, allocator: mem.Allocator) -> (int, fx.Outcome) {
	code, result := effect_with_file(call, preview, launch, out, allocator)
	if !fx.file_close(&call.session.file) && code == 0 {
		// Keep the outcome, including any durable provider receipt.
		code = 1
	}
	return code, result
}

// The caller closes the file after all uses of the pinned snapshot.
@(private = "file")
effect_with_file :: proc(call: ^Call, preview, launch: fx.Digest, out: []u8,
                         allocator: mem.Allocator) -> (code: int, result: fx.Outcome) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := &call.session
	file := spec.file_of(call.cmd.operands)
	if len(out) < 768 {return 1, {category = .Unsent}}
	if call.cmd.mode == .Apply &&
	   (call.cmd.asserted_channel == "" || call.cmd.asserted_channel != spec.channel_of(call.cmd.operands)) {
		return 2, {category = .Denied}
	}
	if privacy, ok := call.cmd.operands.(spec.Privacy); ok && call.cmd.mode == .Apply &&
	   privacy.privacy != call.cmd.asserted_privacy {return 2, {category = .Denied}}
	approval: fx.Approval
	approved_record: Preview_Record
	if call.cmd.mode == .Apply {
		loaded: bool
		approval, approved_record, loaded = load_approval(call)
		if !loaded {return 2, {category = .Denied}}
		prior_input: fx.File_Ref
		prior_plan, built := build_plan(call, approved_record, preview, &prior_input, a)
		if !built {return 2, {category = .Denied}}
		if _, unused := fx.check_approval(&call.ctx, &prior_plan, approval, {}, true); !unused {
			return 2, {category = .Denied}
		}
	}
	if file.path != "" {
		category: fx.Category
		s.ref, category = fx.file_preview(&call.ctx, call.access, call.host.root, file.path, spec.get(call.cmd.id).bounds.file, allocator)
		if category != .Complete {return 1, {category = category}}
		if file.length != 0 && (file.length != s.ref.length || file.sha256 != s.ref.digest) {return 2, {category = .Denied}}
		category = fx.file_pin(&call.ctx, call.access, call.host.root, s.ref, spec.get(call.cmd.id).bounds.file, &s.file, allocator)
		if category != .Complete {return 1, {category = category}}
	}
	state, checked := preflight(call, allocator)
	if !checked {return 2, {category = .Denied}}
	lease: sa.Lease
	defer sa.lease_destroy(&lease)
	if call.cmd.mode == .Apply {
		status: auth.Status
		lease, status = sa.lease(call.host.accounts, &call.bindings[0])
		if status != .Ok {return 2, {category = .Denied}}
	}
	s.credential = bearer(&lease)
	s.initial, checked = initial_wire(call, a)
	if !checked {return 1, {category = .Unsent}}
	wire_seal, valid := fx.wire_digest(&s.initial)
	if !valid {return 1, {category = .Invalid}}
	record := Preview_Record{length = u64le(s.ref.length), state = state, wire = wire_seal,
		digest = s.ref.digest, identity = s.ref.identity}
	input: fx.File_Ref
	plan, built := build_plan(call, record, preview, &input, a)
	if !built {return 1, {category = .Unsent}}
	files := [1]^fx.Checked_File{&s.file}
	if s.ref.length != 0 {plan.pinned = files[:]}
	if call.cmd.mode == .Apply {
		record.issued = approved_record.issued
		if approved_record != record {return 2, {category = .Denied}}
		if preview != {} {
			if _, saved := launch_record(call, approval.id, launch); !saved {return 1, {category = .Unsent}}
		}
		code, result = fx.execute(&call.ctx, &plan, approval, launch, out, allocator)
		return render_resource(code, result, out)
	}
	approval, result.category = fx.issue(&call.ctx, &plan)
	if result.category != .Complete {return 1, result}
	leaf := approval_leaf(approval.id)
	record.issued = i64le(approval.issued)
	if store.create_once(call.ctx.dir, cstring(&leaf[0]), mem.ptr_to_bytes(&record)) != .Durable {
		return 1, {category = .Unsent}
	}
	visibility := ""
	if v, ok := call.cmd.operands.(spec.Privacy); ok {visibility = v.privacy}
	if call.cmd.id == .Video_Upload {visibility = "private"}
	wire_hex, state_hex, resource_hex: [64]u8
	encode_hex(wire_hex[:], wire_seal[:])
	encode_hex(state_hex[:], state[:])
	encode_hex(resource_hex[:], plan.resource[:])
	summary: [512]u8
	line := fmt.bprintf(summary[:], "{{\"operation\":\"%s\",\"scope\":\"force-ssl\",\"visibility\":\"%s\",\"phases\":%d,\"wire\":\"%s\",\"state\":\"%s\",\"targetFingerprint\":\"%s\",\"fileBytes\":%d}}\n",
		spec.get(call.cmd.id).name, visibility, len(plan.phases), string(wire_hex[:]), string(state_hex[:]), string(resource_hex[:]), s.ref.length)
	if len(line) > len(out)-256 {return 1, {category = .Unsent}}
	n := copy(out, line)
	written, rendered := fx.render_approval(out[n:], approval)
	if !rendered {return 1, {category = .Unsent}}
	result.written = n + written
	return 0, result
}

@(private)
render_resource :: proc(code: int, result: fx.Outcome, out: []byte) -> (int, fx.Outcome) {
	result := result
	if result.category == .Complete && result.durable && result.correlation_len != 0 {
		correlation := string(result.correlation[:result.correlation_len])
		if !spec.identifier(correlation) {return 1, result}
		extra: [560]byte
		line := fmt.bprintf(extra[:], "{{\"resourceId\":\"%s\"}}\n", correlation)
		if len(line) > len(out)-result.written {return 1, result}
		result.written += copy(out[result.written:], line)
	}
	return code, result
}
