#+build darwin
package runhost

// Durable operation record for one finalization. One fixed 424 byte
// canonical form. Phases are separate exclusive private files in the
// existing h-ID directory, so the first intent is never rewritten.
// gf-intent is Pending, gf-done is Done, gf-conflict is Conflict and each
// adoption by a new owner is one exclusive gf-a-EPOCH marker.

import gf "../gitfinalize"
import st "../runstore"

@(private)
GF_RECORD_BYTES :: 424
@(private)
GF_MAGIC :: "NKGFREC1"
@(private)
GF_INTENT :: "gf-intent"
@(private)
GF_DONE :: "gf-done"
@(private)
GF_CONFLICT :: "gf-conflict"
@(private)
GF_REVOKE :: "gf-revoke"
@(private)
GF_ADOPT_SCAN :: 4096

@(private)
gf_put64 :: proc(dst: []u8, v: u64) {
	for i in 0 ..< 8 {
		dst[i] = u8((v >> uint(8 * i)) & 255)
	}
}

@(private)
gf_get64 :: proc(src: []u8) -> (v: u64) {
	for i in 0 ..< 8 {
		v |= u64(src[i]) << uint(8 * i)
	}
	return
}

@(private)
gf_encode :: proc(r: gf.Record) -> (out: [GF_RECORD_BYTES]u8) {
	cl := r.claim
	copy(out[:8], GF_MAGIC)
	out[8] = u8(r.phase)
	out[9] = u8(cl.ref_len)
	gf_put64(out[16:], cl.generation.run_id)
	gf_put64(out[24:], cl.generation.revision)
	copy(out[32:64], cl.generation.definition[:])
	copy(out[64:96], cl.generation.policy[:])
	copy(out[96:128], cl.generation.digest[:])
	for i in 0 ..< 4 {
		v := cl.generation.ticket[i]
		for j in 0 ..< 4 {
			out[128 + i * 4 + j] = u8((v >> uint(8 * j)) & 255)
		}
	}
	gf_put64(out[144:], cl.generation.attempt)
	copy(out[152:216], cl.workspace[:])
	copy(out[216:312], cl.ref[:])
	copy(out[312:352], cl.p[:])
	copy(out[352:392], cl.c[:])
	sum := sha256(out[:392])
	copy(out[392:], sum[:])
	return
}

// Decode accepts only canonical bytes. The checksum and every pad byte are checked.
@(private)
gf_decode :: proc(src: []u8) -> (r: gf.Record, ok: bool) {
	if len(src) != GF_RECORD_BYTES || string(src[:8]) != GF_MAGIC {return {}, false}
	if src[8] < 1 || src[8] > 3 || src[9] == 0 || int(src[9]) > gf.MAX_REF {return {}, false}
	for i in 10 ..< 16 {
		if src[i] != 0 {return {}, false}
	}
	sum := sha256(src[:392])
	for i in 0 ..< 32 {
		if src[392 + i] != sum[i] {return {}, false}
	}
	r.phase = gf.Phase(src[8])
	cl := &r.claim
	cl.ref_len = int(src[9])
	cl.generation.run_id = gf_get64(src[16:])
	cl.generation.revision = gf_get64(src[24:])
	copy(cl.generation.definition[:], src[32:64])
	copy(cl.generation.policy[:], src[64:96])
	copy(cl.generation.digest[:], src[96:128])
	for i in 0 ..< 4 {
		for j in 0 ..< 4 {
			cl.generation.ticket[i] |= u32(src[128 + i * 4 + j]) << uint(8 * j)
		}
	}
	cl.generation.attempt = gf_get64(src[144:])
	copy(cl.workspace[:], src[152:216])
	copy(cl.ref[:], src[216:312])
	copy(cl.p[:], src[312:352])
	copy(cl.c[:], src[352:392])
	cl.epoch = 1
	if !gf.ref_valid(string(cl.ref[:cl.ref_len])) || !gf.oid_valid(string(cl.p[:])) || !gf.oid_valid(string(cl.c[:])) {
		return {}, false
	}
	return r, true
}

@(private)
Gf_Slot :: enum u8 {Missing, Valid, Corrupt}

// Read one record file under the held host directory. Missing is distinct
// from corrupt so a damaged record is never treated as absent.
@(private)
gf_read_record :: proc(host_fd: i32, device: u64, name: string, want: gf.Phase) -> (rec: gf.Record, bytes: [GF_RECORD_BYTES]u8, slot: Gf_Slot) {
	n, reason := read_private_file(host_fd, name, bytes[:], GF_RECORD_BYTES, device)
	if reason == .Missing {return {}, bytes, .Missing}
	if reason != .None || n != GF_RECORD_BYTES {return {}, bytes, .Corrupt}
	r, ok := gf_decode(bytes[:])
	if !ok || r.phase != want {return {}, bytes, .Corrupt}
	return r, bytes, .Valid
}

// The host-visible phase of the whole operation.
@(private)
Gf_State :: struct {
	phase:   gf.Phase,
	present: bool,
	intent:  gf.Record,
	bytes:   [GF_RECORD_BYTES]u8,
	valid:   bool, // false for any corrupt or inconsistent combination
}

@(private)
gf_read_state :: proc(host_fd: i32, device: u64) -> (state: Gf_State) {
	intent, ibytes, islot := gf_read_record(host_fd, device, GF_INTENT, .Pending)
	done, dbytes, dslot := gf_read_record(host_fd, device, GF_DONE, .Done)
	conflict, cbytes, cslot := gf_read_record(host_fd, device, GF_CONFLICT, .Conflict)
	state.valid = true
	if islot == .Corrupt || dslot == .Corrupt || cslot == .Corrupt {
		state.valid = false
		return
	}
	if islot == .Missing {
		// Later phases never exist without the first intent.
		state.valid = dslot == .Missing && cslot == .Missing
		return
	}
	state.present = true
	state.phase = .Pending
	state.intent = intent
	state.bytes = ibytes
	if dslot == .Valid && cslot == .Valid {
		state.valid = false
		return
	}
	if dslot == .Valid {
		want := intent
		want.phase = .Done
		if dbytes != gf_encode(want) {state.valid = false}
		state.phase = .Done
	}
	if cslot == .Valid {
		want := intent
		want.phase = .Conflict
		if cbytes != gf_encode(want) {state.valid = false}
		state.phase = .Conflict
	}
	_ = done
	_ = conflict
	return
}

// Count adoption markers in order. A gap is never skipped.
@(private)
gf_epoch :: proc(host_fd: i32) -> (epoch: u64, ok: bool) {
	epoch = 1
	for i in 0 ..< GF_ADOPT_SCAN {
		name := gf_adopt_name(epoch + 1)
		exists, uncertain := entry_exists(host_fd, string(name[:]))
		if uncertain {return 0, false}
		if !exists {return epoch, true}
		epoch += 1
		_ = i
	}
	return 0, false
}

@(private)
gf_adopt_name :: proc(epoch: u64) -> (name: [21]u8) {
	copy(name[:5], "gf-a-")
	hex := id_hex(epoch)
	copy(name[5:], hex[:])
	return
}

@(private)
gf_write_phase :: proc(host_fd: i32, device: u64, name: string, r: gf.Record) -> st.Reason {
	bytes := gf_encode(r)
	if gf_fault(name) {return .IO}
	reason := write_immutable(host_fd, name, bytes[:], device)
	if reason == .Stale {
		// An identical earlier write is accepted, anything else is a conflict.
		_, existing, slot := gf_read_record(host_fd, device, name, r.phase)
		if slot == .Valid && existing == bytes {return .None}
		return .Bad_Result
	}
	return reason
}

@(private)
gf_write_adopt :: proc(host_fd: i32, device: u64, epoch: u64) -> st.Reason {
	name := gf_adopt_name(epoch)
	data: [8]u8
	gf_put64(data[:], epoch)
	return write_immutable(host_fd, string(name[:]), data[:], device)
}
