package google_service_intent

import "core:crypto/hmac"
import "../spec"

Receipt_State :: enum u8 {Unknown, Pending, Succeeded, Failed}

Receipt :: struct {
	state: Receipt_State,
	operation: [2 * spec.MAX_ID_BYTES + len("projects//operations/")]u8,
	length: u16,
}

Receipt_Record :: struct #packed {
	version: u8,
	state: Receipt_State,
	id: ID,
	confirmation: Digest,
	length: u16be,
	name: [len(Receipt{}.operation)]u8,
	tag: Digest,
}

@(private)
receipt_tag :: proc(record: ^Receipt_Record, key: ^Key) -> Digest {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, key[:])
	frame(&ctx, "noko/google-service/receipt/v1")
	hmac.update(&ctx, (cast(^[size_of(Receipt_Record)]u8)record)[:offset_of(Receipt_Record, tag)])
	tag: Digest
	hmac.final(&ctx, tag[:])
	return tag
}

@(private)
safe_receipt_operation :: proc(text: string) -> bool {
	if text == "" {return false}
	start := 0
	for i in 0..<len(text) {
		if text[i] != '/' {continue}
		if !spec.identifier(text[start:i]) {return false}
		start = i + 1
	}
	return spec.identifier(text[start:])
}
