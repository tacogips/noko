#+build darwin
package runhost

// Durable operation record for one finalization. One fixed 424 byte
// canonical form. Phases are separate exclusive private files in the
// existing h-ID directory, so the first intent is never rewritten.
// gf-intent is Pending, gf-done is Done, gf-conflict is Conflict and each
// adoption by a new owner is one exclusive gf-a-EPOCH marker.

import gf "../gitfinalize"
import rs "../runstate"
import st "../runstore"
import "core:sys/posix"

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
// The last epoch a marker may record. Every accepted marker can be read back.
@(private)
GF_EPOCH_CAP :: u64(4096)
@(private)
GF_ADOPT_PREFIX :: "gf-a-"
// Host directory entries beside the markers and the two dot entries: the fixed
// records plus, for each of at most MAX_REVISION revisions, its result, evidence,
// two images and event companion, with room for uncommitted leftovers.
@(private)
GF_HOST_ALLOWANCE :: 8 * int(rs.MAX_REVISION) + 64
// The most entries one marker scan reads before it refuses the directory.
@(private)
GF_VISIT_CAP :: int(GF_EPOCH_CAP) - 1 + 2 + GF_HOST_ALLOWANCE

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
	if !gf.ref_valid(string(cl.ref[:cl.ref_len])) || !gf.oid_valid(string(cl.p[:])) || !gf.oid_valid(string(cl.c[:])) || cl.p == cl.c {
		return {}, false
	}
	// Canonical: a zeroed ref tail and a lowercase hex workspace.
	for i in cl.ref_len ..< gf.MAX_REF {
		if cl.ref[i] != 0 {return {}, false}
	}
	for b in cl.workspace {
		if gf_nibble(b) > 15 {return {}, false}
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

// The newest adoption epoch, 1 with no marker. Every gf-a- name must be a
// private eight byte record of its own epoch and the epochs must run from 2
// without a gap, or the history is refused. One pass over the directory finds
// every marker, so a later one cannot hide behind a gap. Every returned entry
// counts against limit before it is looked at; the first one past it refuses the
// whole scan. visited reports the count.
@(private)
gf_epoch :: proc(host_fd: i32, device: u64, limit := GF_VISIT_CAP, visited: ^int = nil) -> (epoch: u64, ok: bool) {
	// A fresh descriptor, so no shared directory offset moves.
	fd := sys_openat(posix.FD(host_fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return 0, false}
	note_scan(i32(fd))
	dir := posix.fdopendir(fd)
	if dir == nil {
		posix.close(fd)
		return 0, false
	}
	defer _ = posix.closedir(dir)
	count, highest := u64(0), u64(1)
	visits := 0
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(dir)
		if item == nil {
			if posix.errno() != .NONE {return 0, false}
			break
		}
		visits += 1
		if visited != nil {visited^ = visits}
		if visits > limit {return 0, false}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if len(leaf) < len(GF_ADOPT_PREFIX) || leaf[:len(GF_ADOPT_PREFIX)] != GF_ADOPT_PREFIX {continue}
		marker, valid := gf_marker_epoch(leaf)
		if !valid {return 0, false}
		data: [8]u8
		n, reason := read_private_file(host_fd, leaf, data[:], len(data), device)
		if reason != .None || n != len(data) || gf_get64(data[:]) != marker {return 0, false}
		count += 1
		highest = max(highest, marker)
	}
	// Names are unique and lie in [2, highest], so this count means no gap.
	if count != highest - 1 {return 0, false}
	return highest, true
}

// The epoch a marker name spells: the prefix and 16 lowercase hex digits.
@(private)
gf_marker_epoch :: proc(name: string) -> (epoch: u64, ok: bool) {
	if len(name) != len(GF_ADOPT_PREFIX) + 16 {return 0, false}
	for i in len(GF_ADOPT_PREFIX) ..< len(name) {
		digit := gf_nibble(name[i])
		if digit > 15 {return 0, false}
		epoch = epoch << 4 | u64(digit)
	}
	if epoch < 2 || epoch > GF_EPOCH_CAP {return 0, false}
	return epoch, true
}

@(private)
gf_adopt_name :: proc(epoch: u64) -> (name: [21]u8) {
	copy(name[:5], GF_ADOPT_PREFIX)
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
	// gf_epoch could not confirm a marker outside its range.
	if epoch < 2 || epoch > GF_EPOCH_CAP {return .Invalid}
	name := gf_adopt_name(epoch)
	data: [8]u8
	gf_put64(data[:], epoch)
	return write_immutable(host_fd, string(name[:]), data[:], device)
}
