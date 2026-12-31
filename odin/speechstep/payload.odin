// Request shapes and bounded response validation for the two speech routes.
package speechstep

import "core:crypto/sha2"
import "core:encoding/endian"
import "core:encoding/json"
import "core:io"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_TRANSCRIPT_RESPONSE :: 1_000_000
MAX_AUDIO_RESPONSE :: 25_000_000
MAX_AUDIO_INPUT :: 25_000_000
MAX_ENCODED_RESULT :: 65536
MAX_TEXT :: 4096

TRANSCRIBE_PATH :: "/v1/audio/transcriptions"
SYNTHESIZE_PATH :: "/v1/audio/speech"

Audio_Format :: enum u8 {Invalid, Wav, Mp3, Flac, Ogg, Matroska, Mp4, Aac}
Direction :: enum u8 {Invalid, Transcribe, Synthesize}

@(private)
Audio_Descriptor :: struct {filename, content_type: string}

@(private, rodata)
FORMATS := [Audio_Format]Audio_Descriptor{
	.Invalid = {},
	.Wav = {"input.wav", "audio/wav"},
	.Mp3 = {"input.mp3", "audio/mpeg"},
	.Flac = {"input.flac", "audio/flac"},
	.Ogg = {"input.ogg", "audio/ogg"},
	.Matroska = {"input.webm", "audio/webm"},
	.Mp4 = {"input.mp4", "audio/mp4"},
	.Aac = {"input.aac", "audio/aac"},
}

Body :: struct {
	content_type: [96]u8,
	type_size: int,
	bytes: []u8,
	allocator: mem.Allocator,
}

// Borrows body until its next release.
content_type :: proc(body: ^Body) -> string {
	return string(body.content_type[:body.type_size])
}

release :: proc(body: ^Body) {
	if body.bytes != nil {
		mem.zero_slice(body.bytes)
		delete(body.bytes, body.allocator)
	}
	body^ = {}
}

valid_option :: proc "contextless" (value: string) -> bool {
	if len(value) == 0 || len(value) > 256 {return false}
	for b in transmute([]u8)value {
		if !(b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' ||
		     b == '-' || b == '_' || b == '.' || b == ':' || b == '/') {return false}
	}
	return true
}

@(private)
bounded_text :: proc(value: string, limit: int) -> bool {
	return len(value) > 0 && len(value) <= limit && utf8.valid_string(value) &&
	       !strings.contains(value, "\x00") && strings.trim_space(value) != ""
}

// A multipart delimiter is derived from the complete audio input. The check
// prevents a delimiter occurring in either payload part even for arbitrary bytes.
@(private)
make_boundary :: proc(input: []u8, model: string, output: ^[63]u8) -> (string, bool) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, input)
	hash: [32]u8
	sha2.final(&ctx, hash[:])
	prefix := "noko-audio-"
	hex := "0123456789abcdef"
	copy(output[:], prefix)
	for b, i in hash[:24] {
		output[len(prefix) + i*2] = hex[b >> 4]
		output[len(prefix) + i*2 + 1] = hex[b & 15]
	}
	start := len(prefix) + 48
	for pick in 0 ..< len(hex) {
		output[start] = hex[pick]
		boundary := string(output[:start + 1])
		if !strings.contains(string(input), boundary) && !strings.contains(model, boundary) {return boundary, true}
	}
	return "", false
}

// Returns an owned request body. Only model and validated audio bytes come
// from the caller. No supplied file names, MIME strings or header values.
transcribe_body :: proc(model: string, format: Audio_Format, audio: []u8, a: mem.Allocator) -> (Body, bool) {
	if !valid_option(model) || format == .Invalid || int(format) >= len(FORMATS) ||
	   len(audio) == 0 || len(audio) > MAX_AUDIO_INPUT {return {}, false}
	variant := FORMATS[format]
	boundary_buffer: [63]u8
	boundary, ok := make_boundary(audio, model, &boundary_buffer)
	if !ok {return {}, false}
	parts := [?]string{
		"--", boundary, "\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n", model,
		"\r\n--", boundary, "\r\nContent-Disposition: form-data; name=\"file\"; filename=\"", variant.filename,
		"\"\r\nContent-Type: ", variant.content_type, "\r\n\r\n", string(audio), "\r\n--", boundary, "--\r\n",
	}
	n := 0
	for part in parts {n += len(part)}
	body, err := make([]u8, n, a)
	if err != nil {return {}, false}
	at := 0
	for part in parts {at += copy(body[at:], part)}
	out := Body{bytes = body, allocator = a}
	out.type_size = copy(out.content_type[:], "multipart/form-data; boundary=")
	out.type_size += copy(out.content_type[out.type_size:], boundary)
	return out, true
}

@(private)
Buffer :: struct {dst: []u8, used: int}

@(private)
json_write :: proc(ctx: rawptr, mode: io.Stream_Mode, data: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
	if mode != .Write {return 0, .Unsupported}
	buffer := (^Buffer)(ctx)
	if len(data) > len(buffer.dst) - buffer.used {return 0, .Short_Write}
	buffer.used += copy(buffer.dst[buffer.used:], data)
	return i64(len(data)), .None
}

@(private)
encode_json :: proc(value: any, dst: []u8) -> (int, bool) {
	w := Buffer{dst = dst}
	if json.marshal_to_writer({json_write, &w}, value) != nil || w.used == 0 {return 0, false}
	return w.used, true
}

@(private)
Synthesis :: struct {
	model, voice, input: string,
	response_format: string,
}

// Returns owned UTF-8 JSON. The response format is fixed so response and
// downstream bytes are validated by the same WAV contract.
synthesize_body :: proc(model, voice, text: string, a: mem.Allocator) -> (Body, bool) {
	if !valid_option(model) || !valid_option(voice) || !bounded_text(text, MAX_TEXT) {return {}, false}
	dst: [6 * MAX_TEXT + 1024]u8
	defer mem.zero_explicit(&dst, size_of(dst))
	n, success := encode_json(Synthesis{model, voice, text, "wav"}, dst[:])
	if !success {return {}, false}
	bytes, err := make([]u8, n, a)
	if err != nil {return {}, false}
	copy(bytes, dst[:n])
	out := Body{bytes = bytes, allocator = a}
	out.type_size = copy(out.content_type[:], "application/json")
	return out, true
}

@(private)
Transcript :: struct {text: string}

// The caller provides an allocator for parser scratch lasting through this
// call. On return it may release the entire scratch arena.
transcript_result :: proc(raw, dst: []u8, scratch: mem.Allocator) -> (int, bool) {
	if len(raw) == 0 || len(raw) > MAX_TRANSCRIPT_RESPONSE || !utf8.valid_string(string(raw)) {return 0, false}
	value: Transcript
	if json.unmarshal(raw, &value, .JSON, scratch) != nil ||
	   !bounded_text(value.text, MAX_ENCODED_RESULT) {return 0, false}
	return encode_json(value, dst[:min(len(dst), MAX_ENCODED_RESULT)])
}

@(private)
wave_u16 :: proc(raw: []u8) -> u16 {
	n, _ := endian.get_u16(raw, .Little)
	return n
}

@(private)
wave_u32 :: proc(raw: []u8) -> u32 {
	n, _ := endian.get_u32(raw, .Little)
	return n
}

// Bounded RIFF/WAVE PCM. Reject truncated chunks, duplicate format/data,
// inconsistent rate/alignment, and empty or partial samples.
valid_wave :: proc(raw: []u8) -> bool {
	if len(raw) < 44 || len(raw) > MAX_AUDIO_RESPONSE ||
	   string(raw[:4]) != "RIFF" || wave_u32(raw[4:8]) != u32(len(raw) - 8) ||
	   string(raw[8:12]) != "WAVE" {return false}
	align: u32
	have_data := false
	at := 12
	for at < len(raw) {
		if len(raw) - at < 8 {return false}
		kind := string(raw[at:at + 4])
		size := int(wave_u32(raw[at + 4:at + 8]))
		at += 8
		padded := size + (size & 1)
		if padded > len(raw) - at {return false}
		part := raw[at:at + size]
		switch kind {
		case "fmt ":
			if size != 16 || align != 0 || have_data || wave_u16(part[:2]) != 1 {return false}
			channels := u32(wave_u16(part[2:4]))
			rate := wave_u32(part[4:8])
			bits := u32(wave_u16(part[14:16]))
			if channels < 1 || channels > 2 || rate < 8000 || rate > 192000 ||
			   (bits != 8 && bits != 16 && bits != 24 && bits != 32) {return false}
			align = channels * (bits / 8)
			if u32(wave_u16(part[12:14])) != align || wave_u32(part[8:12]) != rate * align {return false}
		case "data":
			if align == 0 || have_data || size == 0 || u32(size) % align != 0 {return false}
			have_data = true
		}
		at += padded
	}
	return have_data
}

// The MIME is a closed choice inferred from the verified snapshot. The
// provider still validates the selected media stream.
input_audio_format :: proc(raw: []u8) -> Audio_Format {
	if len(raw) >= 12 {
		if string(raw[:4]) == "RIFF" {return .Wav if valid_wave(raw) else .Invalid}
		if string(raw[4:8]) == "ftyp" {return .Mp4}
	}
	if len(raw) >= 4 {
		if string(raw[:4]) == "fLaC" {return .Flac}
		if string(raw[:4]) == "OggS" {return .Ogg}
		if raw[0] == 0x1a && raw[1] == 0x45 && raw[2] == 0xdf && raw[3] == 0xa3 {return .Matroska}
		if string(raw[:3]) == "ID3" {return .Mp3}
		if raw[0] == 0xff && raw[1] & 0xf6 == 0xf0 {return .Aac}
		if raw[0] == 0xff && raw[1] & 0xe6 == 0xe2 {return .Mp3}
	}
	return .Invalid
}
