package x

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import soc "../soceffects"
import "spec"

Media_Path :: struct {
	path: string,
	limit: u64,
}

// Like decode_arguments, these entry points borrow decoded strings from the
// supplied arena. Use paths to bind exact reads before obtaining references.
media_input_paths :: proc(id: spec.ID, raw: string, input: []string,
                          a: mem.Allocator) -> ([spec.MAX_ATTACHMENTS]Media_Path, int, bool) {
	root, ok := decode_input_json(raw, a)
	if !ok || root.kind != .Object {return {}, 0, false}
	return media_paths(id, root, input)
}

@(private)
media_paths :: proc(id: spec.ID, root: soc.JSON_Node,
                    input: []string) -> ([spec.MAX_ATTACHMENTS]Media_Path, int, bool) {
	paths: [spec.MAX_ATTACHMENTS]Media_Path
	count: int
	if id == .upload_media || id == .append_media_upload || id == .append_chat_media_upload {
		path, valid := member_kind(root, "filePath", .String)
		if !valid {return {}, 0, false}
		paths[0], count = {path.text, spec.MAX_FILE_BYTES}, 1
	} else {
		if spec.parameter_index(id, "attachments") < 0 {return {}, 0, false}
		attachments, exists := member_kind(root, "attachments", .Array)
		if !exists || len(attachments.items) == 0 || len(attachments.items) > len(paths) {return {}, 0, false}
		count = len(attachments.items)
		for item, i in attachments.items {
			if item.kind != .Object || (len(item.keys) != 2 && len(item.keys) != 3) {return {}, 0, false}
			path, valid := member_kind(item, "filePath", .String)
			kind, known := member_kind(item, "kind", .String)
			if !valid || !known {return {}, 0, false}
			switch kind.text {
			case "image": paths[i] = {path.text, 5_000_000}
			case "gif": paths[i] = {path.text, 15_000_000}
			case "video": paths[i] = {path.text, MEDIA_MAX_ATTACHMENT_BYTES}
			case: return {}, 0, false
			}
			if len(item.keys) == 3 {
				if _, present := member_kind(item, "altText", .String); !present {return {}, 0, false}
			}
		}
	}
	if len(input) != 0 && len(input) != count {return {}, 0, false}
	for path, i in paths[:count] {
		if !spec.absolute_input_path(path.path) || (len(input) != 0 && path.path != input[i]) {return {}, 0, false}
		for previous in paths[:i] {if previous.path == path.path {return {}, 0, false}}
	}
	// Reject unsupported kind combinations, extensions and alt text using
	// the same pure contract as the pinned operands, before opening a file.
	if spec.parameter_index(id, "attachments") >= 0 {
		check: [spec.MAX_ATTACHMENTS]spec.Attachment
		items, _ := soc.json_member(root, "attachments")
		for item, i in items.items {
			kind, _ := soc.json_member(item, "kind")
			k := spec.Attachment_Kind.Image
			if kind.text == "gif" {k = .GIF}
			if kind.text == "video" {k = .Video}
			check[i] = {kind = k, ref = {path = paths[i].path, length = 1, sha256 = {0 = 1}}}
			if alt, present := soc.json_member(item, "altText"); present {check[i].alt = alt.text}
		}
		if !spec.attachments_valid(spec.Attachments(check[:count])) {return {}, 0, false}
	}
	return paths, count, true
}

// Supply only references described under the approved file rights or already
// frozen by the saved host. No input path can replace a literal filePath.
media_decode_arguments :: proc(id: spec.ID, raw: string, refs: []spec.File_Ref,
                                a: mem.Allocator) -> (spec.Arguments, spec.Attachments, bool) {
	root, ok := decode_input_json(raw, a)
	if !ok || root.kind != .Object {return nil, nil, false}
	paths, n, valid := media_paths(id, root, nil)
	if !valid || n != len(refs) {return nil, nil, false}
	for ref, i in refs {
		if ref.path != paths[i].path || !spec.file_ref_valid(ref, paths[i].limit) {return nil, nil, false}
	}
	b := buffer_start(spec.MAX_DOCUMENT, a)
	put(&b, "{")
	sep := ""
	variants: spec.Attachments
	empty_owners := false
	for key, i in root.keys {
		item := root.items[i]
		if key == "attachments" && spec.parameter_index(id, key) >= 0 {
			list := buffer_start(spec.MAX_DOCUMENT, a)
			write_node(&list, item)
			if list.failed {return nil, nil, false}
			variants, ok = decode_attachments(buffer_text(&list), refs, a)
			if !ok {return nil, nil, false}
			continue
		}
		if key == "filePath" && spec.get(id).effect == .Upload {continue}
		if id == .upload_media && key == "additionalOwners" && item.kind == .Array && len(item.items) == 0 {
			empty_owners = true
			continue
		}
		put(&b, sep)
		sep = ","
		quoted(&b, key)
		put(&b, ":")
		write_node(&b, item)
	}
	put(&b, "}")
	if b.failed {return nil, nil, false}
	values, decoded := decode_arguments(id, buffer_text(&b), a)
	if !decoded {return nil, nil, false}
	if slot := spec.parameter_index(id, "filePath"); slot >= 0 {values[slot] = refs[0]}
	if empty_owners {values[spec.parameter_index(id, "additionalOwners")] = []string{}}
	return spec.arguments(id, values), variants, true
}

// Operation-specific help details for the registry owner's existing template.
media_help :: proc(id: spec.ID) -> string {
	#partial switch id {
	case .upload_media:
		return "filePath absolute private file, mediaCategory, optional mediaType/shared/additionalOwners. Bearer api.x.com. Exact --read-grant. Nonempty file up to 512 MiB plus bounded multipart framing. Select ok,payload,id,mediaKey."
	case .append_media_upload:
		return "filePath absolute private file, mediaId, segmentIndex (0–9223372036854775807). Bearer api.x.com. Exact --read-grant. One segment up to 512 MiB, no inferred upload. Select ok,payload,id."
	case .append_chat_media_upload:
		return "filePath absolute private file, id, conversationId, mediaHashKey, segmentIndex (0–9223372036854775807). Bearer api.x.com. Exact --read-grant. One segment up to 512 MiB. Select ok,payload,id."
	case .create_post, .reply_to_post, .quote_post:
		return "Optional attachments [{kind,filePath,altText}]. 1–4 images, one GIF or one video. Exact ordered --read-grant, related upload rights and separate media.status reader. Approval covers uploads and one post."
	case .create_direct_message, .create_direct_message_in_conversation, .create_direct_message_conversation:
		return "Optional attachments [{kind,filePath,altText}]. 1–4 images, one GIF or one video. Exact ordered --read-grant, related upload rights and separate media.status reader. Approval covers uploads and one message."
	}
	return ""
}

// Exact policy selector for standalone append. Chat binds the pair because
// neither the upload ID nor the conversation alone identifies the target.
media_policy_target :: proc(input: spec.Operands, a: mem.Allocator) -> (string, bool) {
	o := input
	#partial switch o.id {
	case .upload_media: return "", true
	case .append_media_upload: return param_text(&o, "mediaId"), true
	case .append_chat_media_upload:
		h: hash.Context
		digest_init(&h, "noko.x.chat-upload-target.v1")
		frame(&h, param_text(&o, "id"))
		frame(&h, param_text(&o, "conversationId"))
		hex: [64]u8
		digest_hex(finish(&h), &hex)
		target, err := strings.concatenate({"sha256:", string(hex[:])}, a)
		return target, err == nil
	}
	return "", false
}
