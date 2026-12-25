package runhost

// Agent result blobs live only under h-IDHEX as r-<sha256(canonical key,ref)>.
// A blob is written only for a canonical agent Complete/Success after
// proposal and before append; orphans never authorize acceptance and a
// collision fails closed. The reader validates key identity, bounds, name,
// bytes, hash and EOF into the borrowed destination.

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
	c := cast(^Result_Ctx)ctx
	fail := proc(dst: []u8, reason: st.Reason) -> (int, st.Reason) {
		if len(dst) > 0 {
			mem.zero_explicit(raw_data(dst), len(dst))
		}
		return 0, reason
	}
	if c == nil || c.host_fd < 0 {
		return fail(dst, .Missing_Result)
	}
	if key.identity != c.identity || ref.size == 0 || ref.size > fr.MAX_RESULT_BYTES ||
	   int(ref.size) > len(dst) || ref.hash == ([32]u8{}) {
		return fail(dst, .Bad_Result)
	}
	name_arr := result_name(key, ref)
	name := string(name_arr[:])
	n, reason := read_private_file(c.host_fd, name, dst, int(ref.size), c.device)
	#partial switch reason {
	case .None:
	case .Missing:
		return fail(dst, .Missing_Result)
	case .Policy:
		return fail(dst, .Policy)
	case .Bad_Result:
		return fail(dst, .Bad_Result)
	case .IO:
		return fail(dst, .IO)
	case:
		return fail(dst, .Bad_Result)
	}
	if n != int(ref.size) || sha256(dst[:n]) != ref.hash || !fr.text_ok(dst[:n], fr.MAX_RESULT_BYTES) {
		return fail(dst, .Bad_Result)
	}
	return n, .None
}

// Stage one verified agent success before append. Idempotent only for the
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
@(private)
marker_present :: proc(host_fd: i32, device: u64) -> bool {
	if host_fd < 0 {
		return false
	}
	nbuf, ok := name_buffer("cancel")
	cname := cname_of(&nbuf)
	if !ok {
		return true
	}
	_, _, _, _, _, _, _, found := named_meta(host_fd, cname)
	if !found {
		// Absent is the common case; distinguish it from uncertainty.
		exists, uncertain := entry_exists(host_fd, "cancel")
		if !exists && !uncertain {
			return false
		}
		return exists || uncertain
	}
	// Any existing cancel entry counts: a valid marker is a cancellation
	// request, and an invalid one blocks launches. Metadata validity is
	// judged at placement time, not here.
	_ = device
	return true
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
