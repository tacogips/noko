package x

import "core:fmt"
import soc "../soceffects"
import "spec"

@(private)
invocation_preview_metadata :: proc(op: ^Operation, plan: ^soc.Plan, out: []u8,
                                     issued_bytes: int) -> (int, bool) {
	cmd := &op.command
	resource, wire: [64]u8
	digest_hex(plan.resource, &resource)
	digest_hex(plan.phases[0].wire, &wire)
	if cmd.id <= .publish_article && op.media == nil && cmd.operands.projection.fields == nil {
		// Preserve the original flat preview record.
		metadata: [240]u8
		block := fmt.bprintf(metadata[:], "{{\"operation\":\"%s\",\"phases\":1,\"requestSha256\":\"%s\",\"resourceSha256\":\"%s\"}}\n",
			spec.get(cmd.id).name, string(wire[:]), string(resource[:]))
		if len(block) > len(out)-issued_bytes {return 0, false}
		return issued_bytes + copy(out[issued_bytes:], block), true
	}
	b := buffer_start(len(out)-issued_bytes, op.allocator)
	put(&b, `{"operation":`)
	quoted(&b, spec.get(cmd.id).name)
	put(&b, `,"phases":`)
	write_value(&b, u64(len(plan.phases)))
	put(&b, `,"resourceSha256":`)
	quoted(&b, string(resource[:]))
	if cmd.id != .send_encrypted_chat_message && cmd.id != .append_chat_media_upload {
		put(&b, `,"requestSha256":`)
		quoted(&b, string(wire[:]))
	}
	put(&b, `,"rights":[`)
	quoted(&b, op.main.need.right.name)
	if op.actor.valid {
		put(&b, ",")
		quoted(&b, op.actor.need.right.name)
	}
	for entry in cmd.related {
		put(&b, ",")
		quoted(&b, entry.right.name)
	}
	put(&b, `],"limits":{"requestBytes":`)
	write_value(&b, op.main.need.limits.request_bytes)
	put(&b, `,"responseBytes":`)
	write_value(&b, op.main.need.limits.response_bytes)
	put(&b, `,"fileBytes":`)
	write_value(&b, op.main.need.limits.file_bytes)
	put(&b, `,"seconds":`)
	write_value(&b, u64(op.main.need.limits.seconds))
	put(&b, `},"files":[`)
	for &file, i in plan.files {
		if i != 0 {put(&b, ",")}
		digest: [64]u8
		digest_hex(file.digest, &digest)
		put(&b, `{"sha256":`)
		quoted(&b, string(digest[:]))
		put(&b, `,"bytes":`)
		write_value(&b, file.length)
		put(&b, "}")
	}
	put(&b, `],"ordered":[`)
	if op.media == nil || op.media.finalize {
		quoted(&b, "Submit")
	} else {
		rows := op.media.state.rows[:op.media.state.count]
		first := 0
		for first < len(rows) {
			end := first+1
			for end < len(rows) && rows[end].kind == rows[first].kind {end += 1}
			if first != 0 {put(&b, ",")}
			put(&b, `{"right":`)
			quoted(&b, rows[first].right.name)
			put(&b, `,"count":`)
			write_value(&b, u64(end-first))
			put(&b, "}")
			first = end
		}
	}
	put(&b, "]}\n")
	if b.failed {return 0, false}
	return issued_bytes + copy(out[issued_bytes:], buffer_text(&b)), true
}
