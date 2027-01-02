package rootresult

// Pure release decision for the explicit root result export. It sees typed
// evidence and one borrowed byte slice. It does no IO and keeps no state. The
// host collects the evidence and owns every buffer and descriptor.

import "core:crypto/sha2"

// Equal to flowrun MAX_JOINED_BYTES. A host test pins the equality.
MAX_BYTES :: 196633

Ref :: struct {
	size: u32,
	hash: [32]u8,
}

// Facts the host established from the pinned store before staging bytes.
// confirmed means identity, binding, policy, receipt, selected head, revision,
// chain digest and the full terminal value agree and replay reached that head.
Evidence :: struct {
	confirmed: bool,
	succeeded: bool,
	present:   bool, // a replayed root value was staged
	declared:  Ref, // the terminal sink Ref from the confirmed receipt
	final_ok:  bool, // every binding recheck after staging passed
}

Denial :: enum u8 {
	None,
	Unconfirmed,
	Not_Succeeded,
	Absent,
	Too_Large,
	Length_Mismatch,
	Digest_Mismatch,
	Final_Binding,
}

// An authorized length of zero is a committed empty result. A denial is never
// the same value as that.
Decision :: struct {
	authorized: bool,
	length:     int,
	denial:     Denial,
}

digest :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return
}

decide :: proc(ev: Evidence, candidate: []u8) -> Decision {
	if !ev.confirmed {return {denial = .Unconfirmed}}
	if !ev.succeeded {return {denial = .Not_Succeeded}}
	if !ev.present {return {denial = .Absent}}
	if len(candidate) > MAX_BYTES {return {denial = .Too_Large}}
	if u64(len(candidate)) != u64(ev.declared.size) {return {denial = .Length_Mismatch}}
	if digest(candidate) != ev.declared.hash {return {denial = .Digest_Mismatch}}
	if !ev.final_ok {return {denial = .Final_Binding}}
	return {authorized = true, length = len(candidate)}
}

// The only output path. The writer accepts the whole slice or fails. A
// denial and an authorized empty value never call it.
Writer :: #type proc(ctx: rawptr, data: []u8) -> bool

Emit :: enum u8 {Denied, Empty, Written, Write_Failed}

emit :: proc(ev: Evidence, candidate: []u8, write: Writer, ctx: rawptr) -> (Emit, Denial) {
	d := decide(ev, candidate)
	if !d.authorized {return .Denied, d.denial}
	if d.length == 0 {return .Empty, .None}
	if write == nil || !write(ctx, candidate[:d.length]) {return .Write_Failed, .None}
	return .Written, .None
}
