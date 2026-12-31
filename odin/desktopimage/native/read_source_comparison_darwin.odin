#+build darwin
package imagenative

import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:slice"

@(private)
source_read_copy_operands :: proc(owner: ^Source_Read_Owner, boundary: Engine_Boundary,
                                  source: ^local.Release_Source) -> bool {
	return !owner._active && boundary.grant == owner._grant && boundary.step == .Private_Copy &&
	       owner._second.allocator.procedure != nil && source == &owner._second
}

@(private)
source_read_compare_stored_impl :: proc(owner: ^Source_Read_Owner, source: ^local.Release_Source,
                                       $checked: bool, c: ^Read_Checks) -> dd.Error {
	if err := source_read_matches_stage_impl(owner, &owner._first, checked, c); err != .None do return err
	if err := source_read_matches_stage_impl(owner, source, checked, c); err != .None do return err
	return source_read_compare_impl(&owner._first, source, checked, c)
}

@(private)
source_read_matches_stage_impl :: proc(owner: ^Source_Read_Owner, source: ^local.Release_Source,
                                       $checked: bool, c: ^Read_Checks) -> dd.Error {
	e := &owner._expected
	if source.build != e.build || source.bundle != e.bundle || source.target != e.target ||
	   string(source.revision[:]) != e.revision || source.description != owner._stage {
		return .Pin
	}
	if !local.release_source_same_continuity(source, source) do return .Identity
	for member, i in owner._stage.members {
		bytes := source.files[i]
		if member.kind == .Directory {
			if bytes != nil do return .Membership
			continue
		}
		if u64(len(bytes)) != member.length do return .Identity
		when checked {
			digest, outcome := read_digest(c, bytes)
			if engine_bad(outcome) do return outcome.primary
			if digest != member.digest do return .Identity
			if member.kind == .Executable {
				// lifetime: the loader borrows c and bytes through its last synchronous tick.
				ok, err := local.release_valid_image_checked(bytes, {c, read_veto})
				if c.stopped do return c.failure.primary
				if !ok || err != .None do return .Identity
			}
		} else {
			if dd.digest_bytes(bytes) != member.digest ||
			   (member.kind == .Executable && !local.release_valid_image(bytes)) {
				return .Identity
			}
		}
	}
	return .None
}

@(private)
source_read_compare_impl :: proc(first, next: ^local.Release_Source, $checked: bool, c: ^Read_Checks) -> dd.Error {
	if !local.release_source_same_continuity(first, next) do return .Identity
	for bytes, i in first.files {
		when checked {
			if err := source_read_compare_bytes(c, bytes, next.files[i]); err != .None do return err
		} else {
			if !slice.equal(bytes, next.files[i]) do return .Stale
		}
	}
	return .None
}

@(private = "file")
source_read_compare_bytes :: proc(c: ^Read_Checks, a, b: []u8) -> dd.Error {
	// As with read_equal, charge both operands. Here a difference is a
	// primary error, so classify it before sampling on return.
	block :: 512 * 1024
	poll_bytes :: int(READ_FILE_BYTE_LIMIT)
	if len(a) != len(b) do return .Stale
	distance := poll_bytes
	for offset := 0; offset < len(a); {
		if o := read_tick(c, 1); engine_bad(o) do return o.primary
		count := min(block, distance / 2, len(a) - offset)
		end := offset + count
		if !slice.equal(a[offset:end], b[offset:end]) do return .Stale
		offset = end
		distance -= 2 * count
		if o := read_check(c, 0, offset < len(a) && distance == 0); engine_bad(o) do return o.primary
		if distance == 0 do distance = poll_bytes
	}
	return .None
}

@(private = "file")
source_read_comparison_ready :: proc(c: ^Read_Checks) -> Engine_Outcome {
	if c == nil || c.failure == nil || c.stopped || c.checking || engine_bad(c.failure^) {
		return read_stop(c, engine_refuse(.Authority))
	}
	return engine_ok()
}

@(private = "file")
source_read_owner_comparison_ready :: proc(owner: ^Source_Read_Owner, c: ^Read_Checks) -> Engine_Outcome {
	if owner == nil do return engine_refuse(.Authority)
	if c == nil || c.failure != &owner._failure {
		if engine_bad(owner._failure) do return read_stop(nil, owner._failure)
		return engine_refuse(.Authority)
	}
	return source_read_comparison_ready(c)
}

@(private = "file")
source_read_comparison_finish :: proc(c: ^Read_Checks, err: dd.Error) -> Engine_Outcome {
	if err != .None do return read_stop(c, engine_refuse(err))
	return read_tick(c, 0)
}

// lifetime: owner, source and the borrowed progress check stay live and
// immutable through the call, except for c and the progress state it owns.
@(private)
source_read_matches_stage_checked :: proc(owner: ^Source_Read_Owner, source: ^local.Release_Source,
                                          c: ^Read_Checks) -> Engine_Outcome {
	if o := source_read_owner_comparison_ready(owner, c); engine_bad(o) do return o
	if source == nil || c.boundary.grant != owner._grant do return read_stop(c, engine_refuse(.Authority))
	return source_read_comparison_finish(c, source_read_matches_stage_impl(owner, source, true, c))
}

// lifetime: both observations and their backing bytes borrow through the
// call. The caller lends the same progress check used by its enclosing read.
@(private)
source_read_compare_checked :: proc(first, next: ^local.Release_Source, c: ^Read_Checks) -> Engine_Outcome {
	if o := source_read_comparison_ready(c); engine_bad(o) do return o
	return source_read_comparison_finish(c, source_read_compare_impl(first, next, true, c))
}

// Check only the stored operands of Private_Copy. The caller retains the
// live checks and all boundary transitions.
// lifetime: the exact second slot and c borrow from the same owner through
// return. The first slot remains the original immutable observation.
@(private)
source_read_compare_stored_checked :: proc(owner: ^Source_Read_Owner, boundary: Engine_Boundary,
                                           source: ^local.Release_Source, c: ^Read_Checks) -> Engine_Outcome {
	if owner == nil || owner._address != owner do return engine_refuse(.Authority)
	if o := source_read_owner_comparison_ready(owner, c); engine_bad(o) do return o
	if !source_read_copy_operands(owner, boundary, source) || c.boundary != boundary {
		return read_stop(c, engine_refuse(.Authority))
	}
	return source_read_comparison_finish(c, source_read_compare_stored_impl(owner, source, true, c))
}
