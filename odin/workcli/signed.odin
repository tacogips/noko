package workcli

// The typed signed handover path shared with the loopback write host
// (docs/migration/noko-graphql-work-control.md). The static part is pure. It
// decodes one canonical request and its detached signature, compares them with
// the launch scope and verifies the proof. It performs no IO and opens no
// directory. Private helpers stay private. Nothing here signs, derives or
// stores a private key.

import wb "../workboard"
import wp "../workplan"

// The launch scope of one signed edit. The caller key is the public key of the
// expected signer and entry is the history entry ID of the exact offline
// request and detached signature.
Signed_Scope :: struct {
	op:       wp.Operation,
	topic:    wb.Topic_ID,
	task:     wb.Task_ID,
	caller:   wb.Key,
	version:  u64, // the expected store version V
	revision: u64, // the expected task revision R
	entry:    wb.Digest,
}

// The outcome of the static checks. scope_ok says the canonical round trip,
// action, topic, task, actor, version and revision all matched. proof_ok says
// the detached signature verified and the recomputed entry ID equals the
// launch entry.
Signed_Check :: struct {
	req:      wp.Handover_Req, // borrows the caller's wire buffer
	entry:    wb.Digest, // the recomputed history entry ID of the exact bytes
	scope_ok: bool,
	proof_ok: bool,
}

// Decode, compare and verify without any IO. wire is owned by the caller and
// released by the caller. Payload and finding of the result borrow it. A
// decoding failure is a usage reason and leaves wire empty.
signed_check :: proc(sc: Signed_Scope, request_hex, signature_hex: string, wire: ^[dynamic]u8) -> (c: Signed_Check, why: Usage) {
	if wp.operation_action(sc.op) == .None {return {}, .Invalid_Request}
	req, parse_why := parse_signed(sc.op, request_hex, signature_hex, wire)
	if parse_why != .None {return {}, parse_why}
	c.req = req
	signed := req.signed
	canon := wb.request_canonical(&signed, context.allocator)
	defer delete(canon, context.allocator)
	round_trip := len(canon) == len(wire^)
	if round_trip {
		for i in 0 ..< len(canon) {
			if canon[i] != wire^[i] {
				round_trip = false
				break
			}
		}
	}
	c.scope_ok = round_trip &&
		signed.action == wp.operation_action(sc.op) &&
		signed.topic == sc.topic &&
		signed.task == sc.task &&
		signed.actor == sc.caller &&
		signed.version == sc.version &&
		signed.revision == sc.revision
	c.entry = wb.entry_id(&signed, req.sig)
	c.proof_ok = wb.signature_ok(&signed, req.sig) && c.entry == sc.entry
	return c, .None
}

// Release the decoded wire with its original allocator.
signed_release :: proc(wire: ^[dynamic]u8) {
	delete(wire^)
	wire^ = nil
}
