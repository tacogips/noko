package runhost

// Result blobs live only under h-IDHEX as r-<sha256(canonical key,ref)>. They
// hold the bytes of a recorded success (an agent's in every journal, another
// recorded kind's only under header.commands, which command version 4 and
// dynamic version 5 set), of a failed step that keeps evidence, and of the
// canonical window overflow closure. rs.record_payload names the reference of
// the first two; replay_stream_read picks the overflow one. A blob is written before its append, orphans never authorize acceptance
// and a collision fails closed. The reader checks key identity, bounds, name,
// bytes, hash and EOF into the borrowed destination, which must hold ref.size
// bytes: replay passes exactly that size, an append may pass a larger buffer.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:sys/posix"

@(private)
Result_Ctx :: struct {
	host_fd:  i32, // pinned h-IDHEX descriptor, -1 when unavailable
	device:   u64,
	identity: rs.Identity,
}

@(private)
result_reader :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, st.Reason) {
	fd, n, reason := result_open(cast(^Result_Ctx)ctx, key, ref, dst)
	close_fd(fd)
	return n, reason
}

// result_reader, leaving the verified descriptor with the caller, who closes it
// with close_fd. Every refusal wipes dst and returns -1.
@(private)
result_open :: proc(c: ^Result_Ctx, key: rs.Key, ref: rs.Ref, dst: []u8) -> (i32, int, st.Reason) {
	fail := proc(fd: i32, dst: []u8, reason: st.Reason) -> (i32, int, st.Reason) {
		close_fd(fd)
		if len(dst) > 0 {
			mem.zero_explicit(raw_data(dst), len(dst))
		}
		return -1, 0, reason
	}
	if c == nil || c.host_fd < 0 {
		return fail(-1, dst, .Missing_Result)
	}
	if key.identity != c.identity || ref.size == 0 || ref.size > fr.MAX_RESULT_BYTES ||
	   int(ref.size) > len(dst) || ref.hash == ([32]u8{}) {
		return fail(-1, dst, .Bad_Result)
	}
	name_arr := result_name(key, ref)
	name := string(name_arr[:])
	fd, n, reason := open_private_file(c.host_fd, name, dst, int(ref.size), c.device)
	#partial switch reason {
	case .None:
	case .Missing:
		return fail(fd, dst, .Missing_Result)
	case .Policy:
		return fail(fd, dst, .Policy)
	case .Bad_Result:
		return fail(fd, dst, .Bad_Result)
	case .IO:
		return fail(fd, dst, .IO)
	case:
		return fail(fd, dst, .Bad_Result)
	}
	if n != int(ref.size) || sha256(dst[:n]) != ref.hash || !fr.text_ok(dst[:n], fr.MAX_RESULT_BYTES) {
		return fail(fd, dst, .Bad_Result)
	}
	return fd, n, .None
}

// Stage one verified result before append. Idempotent only for the
// identical bytes already staged by this run (the resample-and-repropose
// path); any different content under the same name fails closed.
@(private)
stage_result :: proc(ctx: ^Result_Ctx, key: rs.Key, ref: rs.Ref, data: []u8) -> st.Reason {
	if ctx == nil || ctx.host_fd < 0 {
		return .IO
	}
	if ref_of(data) != ref || !fr.text_ok(data, fr.MAX_RESULT_BYTES) {
		return .Bad_Result
	}
	name_arr := result_name(key, ref)
	name := string(name_arr[:])
	reason := write_immutable(ctx.host_fd, name, data, ctx.device)
	if reason == .Stale {
		// Exclusive creation collided: accept only identical staged bytes.
		buf: [fr.MAX_RESULT_BYTES]u8
		n, rerr := read_private_file(ctx.host_fd, name, buf[:], int(ref.size), ctx.device)
		if rerr == .None && n == len(data) {
			same := true
			for b, i in data {
				if buf[i] != b {
					same = false
				}
			}
			mem.zero_explicit(raw_data(buf[:]), len(buf))
			if same {
				return .None
			}
		}
		mem.zero_explicit(raw_data(buf[:]), len(buf))
		return .Bad_Result
	}
	return reason
}

// Monotonic busy-cancel marker: one empty exclusive 0600 file named cancel
// under h-IDHEX. An existing identical valid marker is accepted; an invalid
// marker blocks launches (sampled as cancellation).
// One sample is one lookup. Only a name observed absent lets a launch go on:
// any entry counts, a valid marker being a cancellation request and an invalid
// one blocking launches, and so does a lookup that cannot answer. Metadata
// validity is judged at placement time, not here.
@(private)
marker_present :: proc(host_fd: i32, device: u64, probe: Name_Probe = nil, ctx: rawptr = nil) -> bool {
	if host_fd < 0 {
		return false
	}
	return observe_name(host_fd, "cancel", probe, ctx) != .Absent
}

// Place the cancel marker under a verified h-IDHEX. Idempotent for an
// existing identically valid marker; any other existing content blocks.
@(private)
place_cancel_marker :: proc(host_fd: i32, device: u64) -> st.Reason {
	if host_fd < 0 {
		return .IO
	}
	nbuf, ok := name_buffer("cancel")
	cname := cname_of(&nbuf)
	if !ok {
		return .Invalid
	}
	dev, _, links, size, uid, mode, mok, found := named_meta(host_fd, cname)
	if found {
		// An existing marker is accepted only when it is the identical
		// valid private marker: same device, 0600 single-link empty
		// same-owner, no extended ACL and exact F_GETPATH spelling
		// (marker_name_ok rechecks binding on a fresh descriptor).
		if mok && dev == device && mode == 0o100600 && links == 1 && size == 0 &&
		   uid == u32(posix.geteuid()) && marker_name_ok(host_fd, "cancel", device) {
			return .None
		}
		return .Policy
	}
	exists, uncertain := entry_exists(host_fd, "cancel")
	if exists && !uncertain {
		return .Policy
	}
	if uncertain {
		return .IO
	}
	reason := write_immutable(host_fd, "cancel", nil, device)
	if reason == .Stale {
		// A concurrent creator won the exclusive create. Accept only
		// an identical valid marker (0600, single-link, empty,
		// same-owner, verified name/device/ACL); anything else blocks.
		_, _, links2, size2, uid2, mode2, mok2, found2 := named_meta(host_fd, cname)
		if found2 && mok2 && mode2 == 0o100600 && links2 == 1 && size2 == 0 &&
		   uid2 == u32(posix.geteuid()) && marker_name_ok(host_fd, "cancel", device) {
			return .None
		}
		return .Policy
	}
	return reason
}
