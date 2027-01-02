package x

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import soc "../soceffects"
import "spec"

WRITER_REPLY_BYTES :: 1024 * 1024

@(private)
writer_openapi :: proc "contextless" (id: spec.ID) -> bool {
	return id >= .hide_reply && id <= .initialize_chat_group
}

@(private)
writer_dm :: proc "contextless" (id: spec.ID) -> bool {
	return id >= .create_direct_message && id <= .delete_direct_message
}

// The returned operands borrow input. Normalize before deriving targets,
// binding grants or committing operands. Keep the original v1 shape.
normalize_write :: proc(input: spec.Operands) -> (spec.Operands, bool) {
	o := input
	effect := spec.get(o.id).effect
	if effect != .Write && effect != .Upload {return {}, false}
	if writer_openapi(o.id) {
		if _, write_arm := o.args.(spec.Write_Arguments); !write_arm {return {}, false}
		values := spec.values_of(o.args)
		for parameter, i in spec.get(o.id).parameters {
			if parameter.kind != .Text || parameter.required || values[i] == nil {continue}
			text, ok := values[i].(string)
			if !ok || len(text) > spec.MAX_DOCUMENT || !utf8.valid_string(text) ||
			   strings.contains(text, "\x00") {return {}, false}
			trimmed := strings.trim_space(text)
			values[i] = nil
			if trimmed != "" {values[i] = trimmed}
		}
		o.args = spec.Write_Arguments{values}
	}
	flat, projected := write_policy_operands(o)
	if !projected {return {}, false}
	checked := spec.validate(o.id, flat)
	if checked != .Valid && checked != .Extended {return {}, false}
	if o.id == .create_direct_message_in_conversation &&
	   !dm_conversation(param_text(&o, "conversationId")) {return {}, false}
	return o, true
}

// Selects only the final publication request. The caller must authenticate
// each ID against the ordered, durable upload predecessors of this plan.
publish_wire :: proc(input: spec.Operands, authority, actor: string, media_ids: []string,
                     a: mem.Allocator) -> (soc.Wire, bool) {
	o, valid := normalize_write(input)
	dry, _ := spec.value(&o, "dryRun").(bool)
	if !valid || spec.get(o.id).effect != .Write || dry || o.id == .send_encrypted_chat_message ||
	   len(media_ids) != len(o.attachments) {
		return {}, false
	}
	for id, i in media_ids {
		if !media_valid_id(id) || id == "0" {return {}, false}
		for prior in media_ids[:i] {if id == prior {return {}, false}}
	}
	return build_exact_wire(o, authority, actor, media_ids, a)
}

// Call only with fields resolved from private references bound to this plan.
// This prepares bytes for the normal effect journal and has no send path.
protected_chat_wire :: proc(input: spec.Operands, authority: string, a: mem.Allocator) -> (soc.Wire, bool) {
	o, valid := normalize_write(input)
	if !valid || o.id != .send_encrypted_chat_message {return {}, false}
	return build_exact_wire(o, authority, "", nil, a)
}

// Identifiers describe requirements, never entitlement. The live executor
// owns credential/role checks, exact grant binding and invocation verb.
write_right :: proc(input: spec.Operands) -> (spec.Right, spec.Effect, bool) {
	o, valid := normalize_write(input)
	if !valid {return {}, .Unavailable, false}
	flat, _ := write_policy_operands(o)
	mode, ok := spec.effective(&flat)
	return spec.primary_right(&flat), mode, ok
}

// Validation is one read-authorized POST. This builder takes the supplied
// primary right and rejects the live mutation right irrespective of mode.
rule_validation_wire :: proc(input: spec.Operands, supplied: spec.Right, authority: string,
                             a: mem.Allocator) -> (soc.Wire, bool) {
	o, ok := normalize_write(input)
	dry, _ := spec.value(&o, "dryRun").(bool)
	if !ok || o.id != .update_stream_rules || !dry ||
	   supplied != spec.secondary_right(.Rules_Validate) {return {}, false}
	wire, built := build_exact_wire(o, authority, "", nil, a)
	if !built {return {}, false}
	wire.limits.body = WRITER_REPLY_BYTES
	wire.limits.error_body = 16 * 1024
	return wire, true
}

rule_validation_reply :: proc(input: spec.Operands, supplied: spec.Right, response: ^soc.Response,
                              reply: Write_Reply_Context, a: mem.Allocator) -> (soc.Page, string, bool) {
	right, mode, ok := write_right(input)
	if !ok || input.id != .update_stream_rules || mode != .Read || supplied != right ||
	   response == nil || len(response.body) > WRITER_REPLY_BYTES {return {}, "", false}
	receipt, result := match_write_reply(input, response, reply, a)
	if receipt.category != .Complete && receipt.category != .Partial {return {}, "", false}
	return {items = 1, partial = receipt.category == .Partial}, result, true
}

// Policy operates on a checked flat view. A GraphQL intent additionally
// commits the exact ordered projection and its response keys.
write_policy_operands :: proc(input: spec.Operands) -> (spec.Operands, bool) {
	flat, valid := write_flat(input)
	if !valid {return {}, false}
	if flat.id == .upload_media {
		if _, upload_arm := flat.args.(spec.Upload_Arguments); !upload_arm {return {}, false}
		if owners, present := spec.value(&flat, "additionalOwners").([]string); present && len(owners) == 0 {
			// The multipart writer preserves the explicit empty field.
			values := spec.values_of(flat.args)
			values[spec.parameter_index(flat.id, "additionalOwners")] = nil
			flat.args = spec.Upload_Arguments{values}
		}
	}
	return flat, true
}
