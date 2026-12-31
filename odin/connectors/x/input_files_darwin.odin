package x

import "core:mem"
import "core:strconv"
import soc "../soceffects"
import "spec"

// File reference JSON carries no authority. A later consumer must verify
// the snapshot against an anchored root and a matching explicit file grant.
decode_file_reference :: proc(raw: string, a: mem.Allocator) -> (spec.File_Ref, bool) {
	root, decoded := decode_input_json(raw, a)
	if !decoded || root.kind != .Object || len(root.keys) != 3 {return {}, false}
	path, path_ok := member_kind(root, "path", .String)
	size, size_ok := member_kind(root, "length", .Number)
	hash, hash_ok := member_kind(root, "sha256", .String)
	if !path_ok || !size_ok || !hash_ok {return {}, false}
	read: int
	length, ok := strconv.parse_u64(size.text, 10, &read)
	if !ok || read != len(size.text) {return {}, false}
	ref := spec.File_Ref{path = path.text, length = length}
	if !decode_fixed(hash.text, ref.sha256[:]) || !spec.file_ref_valid(ref, spec.MAX_FILE_BYTES) {
		return {}, false
	}
	return ref, true
}

// Match the literal descriptions to already prepared references in order.
// No I/O, inference, or authority follows from this comparison alone.
decode_attachments :: proc(raw: string, refs: []spec.File_Ref, a: mem.Allocator) -> (spec.Attachments, bool) {
	root, decoded := decode_input_json(raw, a)
	if !decoded || root.kind != .Array || len(root.items) != len(refs) ||
	   len(refs) < 1 || len(refs) > spec.MAX_ATTACHMENTS {return nil, false}
	list: [spec.MAX_ATTACHMENTS]spec.Attachment
	for item, i in root.items {
		if item.kind != .Object || (len(item.keys) != 2 && len(item.keys) != 3) {return nil, false}
		kind, kind_ok := member_kind(item, "kind", .String)
		path, path_ok := member_kind(item, "filePath", .String)
		if !kind_ok || !path_ok || path.text != refs[i].path {return nil, false}
		entry := spec.Attachment{ref = refs[i]}
		switch kind.text {
		case "image": entry.kind = .Image
		case "gif": entry.kind = .GIF
		case "video": entry.kind = .Video
		case: return nil, false
		}
		if alt, present := soc.json_member(item, "altText"); present {
			if alt.kind != .String {return nil, false}
			entry.alt = alt.text
		} else if len(item.keys) != 2 {return nil, false}
		list[i] = entry
	}
	if !spec.attachments_valid(spec.Attachments(list[:len(refs)])) {return nil, false}
	out, err := make([]spec.Attachment, len(refs), a)
	if err != nil {return nil, false}
	copy(out, list[:len(refs)])
	return spec.Attachments(out), true
}
