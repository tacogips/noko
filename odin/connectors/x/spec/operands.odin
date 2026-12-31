package x_spec

import "core:strings"
import "core:unicode/utf8"

MAX_DOCUMENT :: 262144
MAX_ARGS :: 8
MAX_ID_BYTES :: 512
MAX_CURSOR_BYTES :: 4096
MAX_PATH_BYTES :: 4096
MAX_JSON_BYTES :: 16 * 1024 * 1024

Raw_JSON :: distinct string
Value :: union {string, bool, u64, []string, Raw_JSON, File_Ref}
Read_Arguments :: struct {values: [MAX_ARGS]Value}
Write_Arguments :: struct {values: [MAX_ARGS]Value}
Stream_Arguments :: struct {values: [MAX_ARGS]Value}
Local_Arguments :: struct {values: [MAX_ARGS]Value}
Upload_Arguments :: struct {values: [MAX_ARGS]Value}
Arguments :: union {Read_Arguments, Write_Arguments, Stream_Arguments, Local_Arguments, Upload_Arguments}

// All strings and lists borrow the input owner. Only the declared parameter
// slots can be present. Inspect the same operation ID at each boundary.
Operands :: struct {
	id: ID,
	args: Arguments,
	select_fields: Selection,
	timeout_ms: u32,
	correlation: string,
	projection: Projection,
	local: Local_Input,
	attachments: Attachments,
}

Diagnostic :: enum u8 {Invalid, Operation, Argument, Projection, Limits, Valid, Extended}

arguments :: proc(id: ID, values: [MAX_ARGS]Value) -> Arguments {
	switch get(id).effect {
	case .Read: return Read_Arguments{values}
	case .Write: return Write_Arguments{values}
	case .Stream: return Stream_Arguments{values}
	case .Local_Read, .Local_Write: return Local_Arguments{values}
	case .Upload: return Upload_Arguments{values}
	case .Unavailable: return nil
	}
	return nil
}

values_of :: proc(args: Arguments) -> [MAX_ARGS]Value {
	switch v in args {
	case Read_Arguments: return v.values
	case Write_Arguments: return v.values
	case Stream_Arguments: return v.values
	case Local_Arguments: return v.values
	case Upload_Arguments: return v.values
	case nil: return {}
	}
	return {}
}

parameter_index :: proc(id: ID, name: string) -> int {
	for p, index in get(id).parameters {
		if p.name == name {return index}
	}
	return -1
}

value :: proc(o: ^Operands, name: string) -> Value {
	if o == nil {return nil}
	index := parameter_index(o.id, name)
	if index < 0 || index >= MAX_ARGS {return nil}
	return values_of(o.args)[index]
}

digits :: proc(text: string, limit: int) -> bool {
	if len(text) < 1 || len(text) > limit {return false}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return false}
	}
	return true
}

clean :: proc(text: string, limit: int) -> bool {
	if len(text) == 0 || len(text) > limit || !utf8.valid_string(text) {return false}
	for c in transmute([]u8)text {
		if c < ' ' || c == 127 {return false}
	}
	return true
}

path_component :: proc(text: string) -> bool {
	return clean(text, MAX_ID_BYTES) && strings.trim_space(text) != "" && text != "." && text != ".."
}

arg_valid :: proc(kind: Kind, value: Value) -> bool {
	switch kind {
	case .Invalid: return false
	case .Bool:
		_, ok := value.(bool)
		return ok
	case .Int:
		_, ok := value.(u64)
		return ok
	case .File:
		file, ok := value.(File_Ref)
		return ok && file_ref_valid(file, MAX_FILE_BYTES)
	case .Local_Input, .Attachments:
		// Structured operands have dedicated typed carriers.
		return false
	case .JSON:
		raw, ok := value.(Raw_JSON)
		return ok && len(raw) > 0 && len(raw) <= MAX_DOCUMENT
	case .IDs:
		ids, ok := value.([]string)
		if !ok || len(ids) < 1 || len(ids) > 100 {return false}
		for id, i in ids {
			if !digits(id, 19) {return false}
			for prev in ids[:i] {
				if prev == id {return false}
			}
		}
		return true
	case .Text, .ID, .Path, .Conversation, .Cursor:
		text, ok := value.(string)
		if !ok {return false}
		#partial switch kind {
		case .Text:
			return len(text) <= MAX_DOCUMENT && strings.trim_space(text) != "" &&
			       utf8.valid_string(text) && !strings.contains(text, "\x00")
		case .ID: return digits(text, 19)
		case .Path: return path_component(text)
		case .Cursor: return clean(text, MAX_CURSOR_BYTES)
		case .Conversation:
			if !clean(text, MAX_ID_BYTES) {return false}
			for c in transmute([]u8)text {
				if c != '-' && (c < '0' || c > '9') {return false}
			}
			return true
		case:
		}
	}
	return false
}

@(private)
integer_between :: proc(o: ^Operands, key: string, first, last: u64) -> bool {
	v := value(o, key)
	if v == nil {return true}
	number, ok := v.(u64)
	return ok && number >= first && number <= last
}

@(private)
relation_valid :: proc(o: ^Operands) -> bool {
	#partial switch o.id {
	case .search_posts:
		return integer_between(o, "maxResults", 10, 100)
	case .following_timeline:
		return integer_between(o, "maxResults", 1, 100) &&
		       integer_between(o, "maxUsers", 1, 100) &&
		       integer_between(o, "maxResultsPerUser", 5, 100)
	case .stream_sample, .stream_filtered:
		return integer_between(o, "maxEvents", 1, 1000) &&
		       integer_between(o, "durationSeconds", 1, 86400)
	case .append_media_upload, .append_chat_media_upload:
		return integer_between(o, "segmentIndex", 0, u64(max(i64)))
	case .create_direct_message_conversation:
		list, _ := value(o, "participantIds").([]string)
		return len(list) >= 2 && len(list) <= 50
	case .update_stream_rules:
		return value(o, "addJSON") != nil || value(o, "deleteJSON") != nil
	case .create_article_draft:
		return (value(o, "text") != nil) != (value(o, "contentStateJSON") != nil)
	case .update_list:
		return value(o, "name") != nil || value(o, "description") != nil || value(o, "private") != nil
	}
	return true
}

actor_required :: proc(id: ID) -> bool {
	return strings.contains(get(id).path, "{actor}")
}

validate :: proc(id: ID, input: Operands) -> Diagnostic {
	o := input
	row := get(id)
	if o.id != id || row.id == .Invalid || row.effect == .Unavailable || o.args == nil {return .Operation}
	args := values_of(o.args)
	correct_arm := false
	switch _ in o.args {
	case Read_Arguments: correct_arm = row.effect == .Read
	case Write_Arguments: correct_arm = row.effect == .Write
	case Stream_Arguments: correct_arm = row.effect == .Stream
	case Local_Arguments: correct_arm = row.effect == .Local_Read || row.effect == .Local_Write
	case Upload_Arguments: correct_arm = row.effect == .Upload
	case nil:
	}
	if !correct_arm {return .Operation}
	local := row.effect == .Local_Read || row.effect == .Local_Write
	if local {
		if !local_input_valid(id, o.local) {return .Argument}
	} else if o.local.source != nil || o.local.mode != nil {return .Argument}
	if o.attachments != nil && (parameter_index(id, "attachments") < 0 || !attachments_valid(o.attachments)) {
		return .Argument
	}
	for argument, i in args {
		if i >= len(row.parameters) {
			if argument != nil {return .Argument}
			continue
		}
		p := row.parameters[i]
		if p.kind == .Local_Input || p.kind == .Attachments {
			if argument != nil {return .Argument}
			continue
		}
		if argument == nil {
			if p.required {return .Argument}
		} else if !arg_valid(p.kind, argument) {return .Argument}
	}
	if !relation_valid(&o) {return .Argument}
	mode := operand_effect(&o, row.effect)
	if mode == .Unavailable {return .Argument}
	if o.correlation != "" && (!approval_effect(mode) || !clean(o.correlation, 128)) {
		return .Argument
	}
	if o.timeout_ms == 0 || o.timeout_ms > (300000 if row.role == .Writer else 600000) {return .Limits}
	if o.projection.fields != nil || o.projection.root_alias != "" {
		if o.select_fields != {} || !projection_valid(id, o.projection) {return .Projection}
		return .Extended
	}
	if o.select_fields.count == 0 || int(o.select_fields.count) > len(o.select_fields.fields) {return .Projection}
	for field, i in o.select_fields.fields {
		if i >= int(o.select_fields.count) {
			if field != "" {return .Projection}
			continue
		}
		allowed := false
		for name in row.fields {if field == name {allowed = true; break}}
		if !allowed {return .Projection}
		for prior in o.select_fields.fields[:i] {
			if field == prior {return .Projection}
		}
	}
	// Existing flat wire callers accept only Valid. Extended is admitted
	// by effective after complete structural validation, for lane consumers.
	return .Extended if local || o.attachments != nil else .Valid
}

// Wire coverage is separate from discovery. A route also needs public
// projection, current policy and a complete execution lifecycle.
single_request :: proc(id: ID) -> bool {
	row := get(id)
	return (row.effect == .Read && id != .following_timeline) || row.effect == .Write
}

routable :: proc(id: ID) -> bool {
	// This inventory covers the single-request routes with a checked reply.
	// Remaining IDs stay reserved until their native lifecycle is implemented.
	return id == .account_me || id == .posts || id == .search_posts || id == .following_timeline || id == .stream_sample || id == .stream_filtered ||
	       (id >= .create_post && id <= .publish_article)
}
