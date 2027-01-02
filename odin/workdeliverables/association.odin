package workdeliverables

// The association decision. It reads one board image that the workboard store
// loaded and validated through production history replay. It grants nothing to
// a caller flag. The decision accepts a fence only when the signed history
// holds an Accept for exactly that delivery, the managed task is still in the
// Accepted phase for the same generation, attempt and head, and the task
// revision is the signed pre-revision plus one. Unrelated board edits leave
// the association intact. A retry, supersede or reopen moves the fences and so
// retires it.

import wb "../workboard"
import "core:crypto/sha2"
import "core:mem"

Association :: struct {
	board_version: u64,
	// Signed delivery bytes. Borrowed from the state, valid until its release.
	payload:       []u8,
}

@(private)
find_entry :: proc(s: ^wb.State, id: Digest) -> ^wb.Entry {
	for &e in s.handover.log {
		if e.id == id {return &e}
	}
	return nil
}

// Decide one fence against the image. device and inode are the identity of
// the open work directory as measured by the store.
associate :: proc(s: ^wb.State, device, inode: u64, f: Fence) -> (a: Association, why: Reason) {
	h := &s.handover
	if !h.bound || device == 0 || inode == 0 || h.device != device || h.inode != inode || h.nonce == ([16]u8{}) {return {}, .Foreign}
	if f.task == 0 || f.delivery == (Digest{}) || f.accept == (Digest{}) {return {}, .Invalid}
	ti := wb.find_task(s, f.task)
	if ti < 0 {return {}, .Absent}
	t := &s.tasks[ti]
	if t.kind != .Task || t.topic != f.topic {return {}, .Denied}
	mi := wb.managed_index(h, f.task)
	if mi < 0 {return {}, .Denied}
	m := h.tasks[mi]
	if m.phase != .Accepted || t.status != .Done {return {}, .Denied}
	if m.generation != f.generation || m.attempt != f.attempt || m.delivery != f.delivery || m.head != f.accept || t.revision != f.revision {return {}, .Stale}
	acc := find_entry(s, f.accept)
	del := find_entry(s, f.delivery)
	if acc == nil || del == nil {return {}, .Corrupt}
	ar, dr := &acc.req, &del.req
	if ar.action != .Accept || ar.task != f.task || ar.ref != f.delivery || ar.generation != f.generation || ar.attempt != f.attempt {return {}, .Corrupt}
	if dr.action != .Deliver || dr.task != f.task || dr.generation != f.generation || dr.attempt != f.attempt || len(dr.payload) == 0 || len(dr.payload) > MAX_PAYLOAD {return {}, .Corrupt}
	if wb.entry_id(ar, acc.sig) != acc.id || !wb.signature_ok(ar, acc.sig) || wb.entry_id(dr, del.sig) != del.id || !wb.signature_ok(dr, del.sig) {return {}, .Corrupt}
	if ar.revision == max(u64) || ar.revision + 1 != t.revision {return {}, .Corrupt}
	return Association{board_version = s.version, payload = dr.payload}, .None
}

sha256_of :: proc(data: []u8) -> (d: Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, d[:])
	return
}

// Equal metadata alone never matches. Length, digest and every byte must.
payload_matches :: proc(a: Association, bytes: []u8) -> bool {
	if len(bytes) == 0 || len(bytes) != len(a.payload) {return false}
	if sha256_of(bytes) != sha256_of(a.payload) {return false}
	return mem.compare(bytes, a.payload) == 0
}

@(private)
put_u64 :: proc(out: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 {append(out, u8(v >> (8 * u64(i))))}
}

@(private)
put_blob :: proc(out: ^[dynamic]u8, b: []u8) {
	n := u32(len(b))
	for i in 0 ..< 4 {append(out, u8(n >> (8 * u32(i))))}
	append(out, ..b)
}

ID_MAGIC :: "NKWDLV01"

// Versioned length delimited identity. Observation version and sequence are
// excluded so an exact retry derives the same ID.
record_id :: proc(f: Fence, kind: Kind, meta: []u8, digest: Digest, length: u64) -> Digest {
	out := make([dynamic]u8, 0, 256 + len(meta), context.temp_allocator)
	defer delete(out)
	append(&out, ID_MAGIC)
	t := f.topic
	append(&out, t.n)
	append(&out, ..t.bytes[:t.n])
	put_u64(&out, u64(f.task))
	put_u64(&out, f.revision)
	put_u64(&out, f.generation)
	put_u64(&out, f.attempt)
	d, a, g := f.delivery, f.accept, digest
	append(&out, ..d[:])
	append(&out, ..a[:])
	append(&out, u8(kind))
	put_blob(&out, meta)
	append(&out, ..g[:])
	put_u64(&out, length)
	return sha256_of(out[:])
}
