package flowplan

import "core:strconv"

Media_Op :: enum u8 {Invalid, Video_Frames, Audio_Segments, Speech_To_Text, Text_To_Speech}
MEDIA_MAX_INPUTS :: 16
MEDIA_MAX_PRODUCTS :: 128
MEDIA_MAX_SPEECH_TEXT :: 4096

@(private, rodata)
MEDIA_OP_NAMES := [Media_Op]string{.Invalid = "", .Video_Frames = "video-frames", .Audio_Segments = "audio-segments", .Speech_To_Text = "speech-to-text", .Text_To_Speech = "text-to-speech"}

media_op_name :: proc(op: Media_Op) -> string {
	if int(op) >= len(MEDIA_OP_NAMES) {return ""}
	return MEDIA_OP_NAMES[op]
}

parse_media_op :: proc(name: string) -> Media_Op {
	for op in Media_Op {
		if op != .Invalid && MEDIA_OP_NAMES[op] == name {return op}
	}
	return .Invalid
}

Video_Options :: struct {
	interval_seconds, dedupe_threshold: f64,
	width: u32,
}

Audio_Options :: struct {
	segment_seconds, silence_noise_db, silence_min_seconds: f64,
}

Media_View :: struct {
	op: Media_Op,
	video: Video_Options,
	audio: Audio_Options,
	timeout_ms: u32, // zero means absent
	attachment_index: u32,
	from_product: bool,
	producer: Node_Index, // valid when from_product
	text, provider: string, // synthesis only, borrowed from the plan
}

@(private)
Media_Record :: struct {
	op: Media_Op,
	video: Video_Options,
	audio: Audio_Options,
	timeout_ms, attachment_index: u32,
	from_node, text, provider: Span,
	producer: Node_Index,
}

@(private)
media_number :: proc(s: ^Schema, i: u32) -> (f64, bool) {
	t := s.tape[i]
	return strconv.parse_f64(string(s.source[t.start:t.end]))
}

@(private)
media_range :: proc(s: ^Schema, i: u32, low, high: f64) -> bool {
	if i == 0 {return true}
	if s.tape[i].kind != .Number {return reject(s, i, .Wrong_Type)}
	value, ok := media_number(s, i)
	return ok && low <= value && value <= high || reject(s, i, .Invalid_Value)
}

@(private)
media_integer :: proc(s: ^Schema, i, low, high: u32) -> bool {
	if i == 0 {return true}
	t := s.tape[i]
	if t.kind != .Number {return reject(s, i, .Wrong_Type)}
	value: u32
	for ch in s.source[t.start:t.end] {
		if ch < '0' || ch > '9' {return reject(s, i, .Invalid_Value)}
		digit := u32(ch - '0')
		if digit > high || value > (high - digit) / 10 {return reject(s, i, .Invalid_Value)}
		value = value * 10 + digit
	}
	return low <= value || reject(s, i, .Invalid_Value)
}

@(private)
schema_media :: proc(s: ^Schema, obj: u32) -> bool {
	if s.tape[obj].kind != .Object {return reject(s, obj, .Wrong_Type)}
	op := lookup_member(s, obj, "op")
	if !required(s, obj, op, "op") {return false}
	if s.tape[op].kind != .Text {return reject(s, op, .Wrong_Type)}
	f: Fields
	switch parse_media_op(decoded(s, op)) {
	case .Invalid: return reject(s, op, .Unsupported)
	case .Video_Frames:
		if !fields(s, obj, {"op", "options"}, 2, &f) {return false}
		if !fields(s, f.values[1], {"intervalSeconds", "dedupeThreshold", "width", "timeoutMs"}, 0, &f) {return false}
		return media_range(s, f.values[0], 1, 600) &&
		       media_range(s, f.values[1], 0, 1) &&
		       media_integer(s, f.values[2], 2, 7680) &&
		       media_integer(s, f.values[3], 1, max(u32))
	case .Audio_Segments:
		if !fields(s, obj, {"op", "attachmentIndex", "fromNode", "segmentSeconds", "silenceNoiseDb", "silenceMinSeconds", "timeoutMs"}, 1, &f) {return false}
		return schema_audio_attachment(s, f.values[1], f.values[2]) &&
		       media_range(s, f.values[3], 30, 600) &&
		       media_range(s, f.values[4], -100, 0) &&
		       media_range(s, f.values[5], 0.05, 10) &&
		       media_integer(s, f.values[6], 1, max(u32))
	case .Speech_To_Text:
		return fields(s, obj, {"op", "attachmentIndex", "fromNode"}, 1, &f) &&
		       schema_audio_attachment(s, f.values[1], f.values[2])
	case .Text_To_Speech:
		if !fields(s, obj, {"op", "text", "provider"}, 2, &f) || !text_field(s, f.values[1]) {return false}
		text := decoded(s, f.values[1])
		if len(text) == 0 || len(text) > MEDIA_MAX_SPEECH_TEXT {return reject(s, f.values[1], .Invalid_Text)}
		return f.values[2] == 0 || id_field(s, f.values[2])
	}
	return false
}

@(private)
schema_audio_attachment :: proc(s: ^Schema, index, from: u32) -> bool {
	if from != 0 && !id_field(s, from) {return false}
	limit := MEDIA_MAX_PRODUCTS if from != 0 else MEDIA_MAX_INPUTS
	return media_integer(s, index, 0, u32(limit - 1))
}

@(private)
media_uint :: proc(s: ^Schema, obj: u32, field: string, default_value: u32 = 0) -> u32 {
	i := lookup_member(s, obj, field)
	return validated_uint(s, i) if i != 0 else default_value
}

@(private)
media_float :: proc(s: ^Schema, obj: u32, field: string, default_value: f64) -> f64 {
	i := lookup_member(s, obj, field)
	if i == 0 {return default_value}
	value, _ := media_number(s, i)
	return value
}

@(private)
media_span :: proc(s: ^Schema, obj: u32, field: string) -> Span {
	i := lookup_member(s, obj, field)
	return token_span(s.tape[i]) if i != 0 else {}
}

@(private)
lower_media :: proc(p: ^Preparation, b: ^Backing, index: int, node: u32) {
	s := &p.schema
	obj := lookup_member(s, node, "media")
	record := &b.media_ops[index]
	record.op = parse_media_op(decoded(s, lookup_member(s, obj, "op")))
	switch record.op {
	case .Invalid: unreachable()
	case .Video_Frames:
		options := lookup_member(s, obj, "options")
		record.video = {
			interval_seconds = media_float(s, options, "intervalSeconds", 10),
			dedupe_threshold = media_float(s, options, "dedupeThreshold", 0.15),
			width = media_uint(s, options, "width", 960),
		}
		record.timeout_ms = media_uint(s, options, "timeoutMs")
	case .Audio_Segments:
		record.audio = {
			segment_seconds = media_float(s, obj, "segmentSeconds", 180),
			silence_noise_db = media_float(s, obj, "silenceNoiseDb", -35),
			silence_min_seconds = media_float(s, obj, "silenceMinSeconds", 0.4),
		}
		record.timeout_ms = media_uint(s, obj, "timeoutMs")
		fallthrough
	case .Speech_To_Text:
		record.attachment_index = media_uint(s, obj, "attachmentIndex")
		record.from_node = media_span(s, obj, "fromNode")
	case .Text_To_Speech:
		record.provider = media_span(s, obj, "provider")
		record.text = media_span(s, obj, "text")
	}
}

// The view borrows the immutable plan until release.
media :: proc(plan: ^Plan, index: Node_Index) -> (Media_View, bool) {
	b := backing(plan)
	if b == nil || u32(index) >= b.graph.n_nodes || b.graph.nodes[index].kind != .Media {return {}, false}
	r := &b.media_ops[index]
	if r.op == .Invalid {return {}, false}
	return {
		op = r.op, video = r.video, audio = r.audio, timeout_ms = r.timeout_ms,
		attachment_index = r.attachment_index, from_product = r.from_node.size != 0, producer = r.producer,
		provider = material(b.pool, r.provider), text = material(b.pool, r.text),
	}, true
}
