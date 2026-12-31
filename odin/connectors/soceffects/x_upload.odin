package soc_effects

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

X_LEGACY_UPLOAD_HOST :: "upload.twitter.com"
X_Upload :: enum u8 {Invalid, Initialize, Append, Finalize, Status, Metadata}

@(private)
x_media_id :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > 20 || value[0] == '0' {return false}
	n: u64
	for byte in transmute([]u8)value {
		if byte < '0' || byte > '9' {return false}
		digit := u64(byte - '0')
		if n > (max(u64)-digit)/10 {return false}
		n = 10*n + digit
	}
	return true
}

@(private)
upload_content_type :: proc(wire: ^Wire) -> string {
	for field in wire.headers {
		if strings.equal_fold(field.name, "content-type") {return field.value}
	}
	return ""
}

@(private)
legacy_mime :: proc(value: string, form: bool) -> string {
	major, sep, minor := strings.partition(value, "%2F" if form else "/")
	if sep == "" {return ""}
	if major == "image" {
		switch minor {
		case "png", "jpeg", "webp": return "TweetImage"
		case "gif": return "TweetGif"
		}
	}
	if major == "video" && (minor == "mp4" || minor == "quicktime" || minor == "webm") {return "TweetVideo"}
	return ""
}

@(private)
take_upload_literal :: proc(cursor: ^string, expected: string) -> bool {
	if !strings.has_prefix(cursor^, expected) {return false}
	cursor^ = cursor^[len(expected):]
	return true
}

@(private)
legacy_append_valid :: proc(wire: ^Wire, boundary: string) -> bool {
	if len(boundary) == 0 || len(boundary) > 70 {return false}
	for c in transmute([]u8)boundary {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	prefix, suffix := string(wire.prefix), string(wire.suffix)
	if !take_upload_literal(&prefix, "--") || !take_upload_literal(&prefix, boundary) ||
	   !take_upload_literal(&prefix, "\r\nContent-Disposition: form-data; name=\"command\"\r\n\r\nAPPEND\r\n--") ||
	   !take_upload_literal(&prefix, boundary) ||
	   !take_upload_literal(&prefix, "\r\nContent-Disposition: form-data; name=\"media_id\"\r\n\r\n") ||
	   !take_upload_literal(&prefix, wire.correlation) || !take_upload_literal(&prefix, "\r\n--") ||
	   !take_upload_literal(&prefix, boundary) ||
	   !take_upload_literal(&prefix, "\r\nContent-Disposition: form-data; name=\"segment_index\"\r\n\r\n") {return false}
	segment, separator, rest := strings.partition(prefix, "\r\n--")
	if separator == "" || (segment != "0" && !x_media_id(segment)) || len(segment) > 3 {return false}
	index, valid := strconv.parse_u64(segment, 10)
	chunk :: 1024*1024
	if !valid || index >= 512 || wire.region.offset != index*chunk || wire.region.length > chunk {return false}
	if !take_upload_literal(&rest, boundary) ||
	   !take_upload_literal(&rest, "\r\nContent-Disposition: form-data; name=\"media\"; filename=\"media\"\r\nContent-Type: ") ||
	   !strings.has_suffix(rest, "\r\n\r\n") || legacy_mime(rest[:len(rest)-4], false) == "" {return false}
	return take_upload_literal(&suffix, "\r\n--") && take_upload_literal(&suffix, boundary) && suffix == "--\r\n"
}

@(private)
legacy_metadata_valid :: proc(wire: ^Wire) -> bool {
	if len(wire.body) == 0 || len(wire.body) > 8192 {return false}
	storage: [32*1024]u8
	arena: mem.Arena
	mem.arena_init(&arena, storage[:])
	node, parsed := decode_json(string(wire.body), {8192, 3, 6, 2, 16}, mem.arena_allocator(&arena))
	if parsed != .Valid || node.kind != .Object || len(node.keys) != 2 {return false}
	id, found := json_member(node, "media_id")
	alt, has_alt := json_member(node, "alt_text")
	if !found || id.kind != .String || id.text != wire.correlation ||
	   !has_alt || alt.kind != .Object || len(alt.keys) != 1 {return false}
	text, present := json_member(alt, "text")
	return present && text.kind == .String && strings.trim_space(text.text) != "" && utf8.rune_count_in_string(text.text) <= 1000
}

// Shared by the OAuth1 signer before any credential is attached and by
// transport after attaching it. This audience is never a general X host.
x_legacy_upload_shape :: proc(wire: ^Wire) -> bool {
	if wire == nil || wire.authority != X_LEGACY_UPLOAD_HOST || wire.sealed_target != nil ||
	   wire.developer_token != nil || wire.streamed || wire.transient_attempts > 1 ||
	   wire.limits.body == 0 || wire.limits.body > 1024*1024 {return false}
	upload :: "/1.1/media/upload.json"
	form :: "application/x-www-form-urlencoded"
	if wire.x_upload == .Status {
		prefix :: upload + "?command=STATUS&media_id="
		return wire.method == .GET && wire.file == nil && len(wire.body) == 0 &&
			x_media_id(wire.correlation) && strings.has_prefix(wire.target, prefix) &&
			wire.target[len(prefix):] == wire.correlation
	}
	if wire.method != .POST {return false}
	content_type := upload_content_type(wire)
	if wire.x_upload == .Metadata {
		return wire.target == "/1.1/media/metadata/create.json" && content_type == "application/json" &&
			wire.file == nil && x_media_id(wire.correlation) && legacy_metadata_valid(wire)
	}
	if wire.target != upload {return false}
	switch wire.x_upload {
	case .Initialize:
		if wire.file != nil || content_type != form || wire.correlation != "" {return false}
		command, _, rest := strings.partition(string(wire.body), "&")
		size, _, media := strings.partition(rest, "&")
		mime, _, category := strings.partition(media, "&")
		if command != "command=INIT" || !strings.has_prefix(size, "total_bytes=") ||
		   !strings.has_prefix(mime, "media_type=") || !strings.has_prefix(category, "media_category=") {
			return false
		}
		total := size[len("total_bytes="):]
		if !x_media_id(total) {return false}
		count, valid := strconv.parse_u64(total, 10)
		want := legacy_mime(mime[len("media_type="):], true)
		if !valid || want == "" || category[len("media_category="):] != want {return false}
		switch want {
		case "TweetImage": return count <= 5_000_000
		case "TweetGif": return count <= 15_000_000
		case "TweetVideo": return count <= 512_000_000
		}
		return false
	case .Append:
		boundary_prefix :: "multipart/form-data; boundary="
		return wire.file != nil && wire.region.length <= 1024*1024 && x_media_id(wire.correlation) &&
			strings.has_prefix(content_type, boundary_prefix) &&
			legacy_append_valid(wire, content_type[len(boundary_prefix):])
	case .Finalize:
		prefix :: "command=FINALIZE&media_id="
		body := string(wire.body)
		return wire.file == nil && content_type == form && x_media_id(wire.correlation) &&
			strings.has_prefix(body, prefix) && body[len(prefix):] == wire.correlation
	case .Status, .Metadata, .Invalid: return false
	}
	return false
}

@(private)
wire_host_allowed :: proc(family: Family, wire: ^Wire) -> bool {
	if wire.x_upload == .Invalid {return host_allowed(family, wire.authority)}
	credential, present := wire.credential.?
	return family == .X && present && credential.value != nil && x_legacy_upload_credential(wire)
}

@(private)
x_legacy_upload_credential :: proc(wire: ^Wire) -> bool {
	credential, present := wire.credential.?
	return present && credential.host == X_LEGACY_UPLOAD_HOST && credential.header == "Authorization" &&
		credential.prefix == "OAuth " && x_legacy_upload_shape(wire)
}
