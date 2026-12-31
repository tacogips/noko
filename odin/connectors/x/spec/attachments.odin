package x_spec

import "core:strings"
import "core:unicode/utf8"

MAX_ATTACHMENTS :: 4
MAX_FILE_BYTES :: 512 * 1024 * 1024

Attachment_Kind :: enum u8 {Invalid, Image, GIF, Video}
Attachment :: struct {
	kind: Attachment_Kind,
	ref: File_Ref,
	alt: Maybe(string),
}

// Ordered and borrowed through the operation. An explicitly present list
// must be nonempty. The media owner separately verifies the bytes and pins.
Attachments :: distinct []Attachment

file_ref_valid :: proc(ref: File_Ref, limit: u64) -> bool {
	return clean(ref.path, MAX_PATH_BYTES) && ref.length > 0 &&
	       ref.length <= limit && ref.sha256 != {}
}

@(private)
attachment_extension :: proc(path: string) -> Attachment_Kind {
	at := strings.last_index_byte(path, '.')
	if at < 0 {return .Invalid}
	ext := path[at+1:]
	for candidate in ([?]string{"jpg", "jpeg", "png", "webp"}) {
		if strings.equal_fold(ext, candidate) {return .Image}
	}
	if strings.equal_fold(ext, "gif") {return .GIF}
	for candidate in ([?]string{"mp4", "mov", "webm"}) {
		if strings.equal_fold(ext, candidate) {return .Video}
	}
	return .Invalid
}

@(private)
attachment_alt_valid :: proc(alt: string) -> bool {
	if len(alt) > 4000 || !utf8.valid_string(alt) || strings.trim_space(alt) == "" ||
	   strings.contains(alt, "\x00") {return false}
	count := 0
	for _ in alt {count += 1}
	return count <= 1000
}

attachments_valid :: proc(list: Attachments) -> bool {
	if len(list) < 1 || len(list) > MAX_ATTACHMENTS {return false}
	for attachment, i in list {
		limit: u64
		switch attachment.kind {
		case .Invalid: return false
		case .Image: limit = 5_000_000
		case .GIF: limit = 15_000_000
		case .Video: limit = 512_000_000
		case: return false
		}
		if (len(list) != 1 && attachment.kind != .Image) || !file_ref_valid(attachment.ref, limit) ||
		   !absolute_input_path(attachment.ref.path) || attachment_extension(attachment.ref.path) != attachment.kind {return false}
		if alt, present := attachment.alt.?; present {
			if attachment.kind == .Video || !attachment_alt_valid(alt) {return false}
		}
		for prior in list[:i] {
			if prior.ref.path == attachment.ref.path {return false}
		}
	}
	return true
}

// Lexical check only. The host verifies the anchor, file type, identity,
// and snapshot under the exact grant before consuming any file.
absolute_input_path :: proc(path: string) -> bool {
	if !clean(path, MAX_PATH_BYTES) || path[0] != '/' || strings.contains(path, "\\") {return false}
	rest := path[1:]
	for {
		component, separator, tail := strings.partition(rest, "/")
		if component == "" || component == "." || component == ".." {return false}
		if separator == "" {return true}
		rest = tail
	}
}
