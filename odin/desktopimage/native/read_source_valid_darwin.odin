#+build darwin
package imagenative

import "core:crypto/sha2"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

@(private = "file")
SOURCE_VALID_POLL_BYTES :: 16 * SOURCE_COPY_COMPARE_CHUNK

// lifetime: the source, request, custody and checks are borrowed synchronously.
// Only the caller's progress latch changes. The source and owner are read-only.
@(private)
source_copy_source_valid_checked :: proc(
	c: ^Read_Checks, o: ^Source_Copy_Owner, r: Source_Copy_Request, source: ^local.Release_Source,
) -> Engine_Outcome {
	if out := source_copy_source_valid_impl(o, r, source, true, c); engine_bad(out) {
		return read_stop(c, out)
	}
	return engine_ok()
}

// Like the legacy digest pass, the checked pass calls current before each
// hash block. Current supplies no clock sample, so only Read_Checks can refresh
// its sampled time and units. Compare the final digest before any later tick.
@(private = "file")
source_valid_content :: proc(
	o: ^Source_Copy_Owner, r: Source_Copy_Request, m: dd.Member, bytes: []u8, $checked: bool, c: ^Read_Checks,
) -> Engine_Outcome {
	when checked {
		if o == nil || o._custody.current == nil || o._boundary != r.boundary do return engine_refuse(.Authority)
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	for offset := 0; offset < len(bytes); {
		when checked {
			force := offset != 0 && offset % SOURCE_VALID_POLL_BYTES == 0
			if out := read_check(c, 1, force); engine_bad(out) do return out
		}
		if now := source_copy_current(o, .Forward); engine_bad(now) do return now
		when checked {
			if out := read_tick(c, 0); engine_bad(out) do return out
		}
		end := offset + min(SOURCE_COPY_COMPARE_CHUNK, len(bytes) - offset)
		sha2.update(&h, bytes[offset:end])
		offset = end
	}
	digest: dd.Digest
	sha2.final(&h, digest[:])
	if digest != m.digest do return engine_refuse(.Stale)
	when checked {
		if out := read_tick(c, 0); engine_bad(out) do return out
	}
	if m.kind == .Executable {
		when checked {
			ok, err := local.release_valid_image_checked(bytes, {c, read_veto})
			if err != .None {
				// The outer join restores the full saved outcome on veto.
				return engine_refuse(err)
			}
			if !ok do return engine_refuse(.Image)
		} else {
			if !local.release_valid_image(bytes) do return engine_refuse(.Image)
		}
	}
	return engine_ok()
}

// Description strings are borrowed and need not have a bounded length at this
// predicate. Charge both operands, and classify mismatch before a return tick.
@(private = "file")
source_valid_equal :: proc(a, b: string, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	when checked {
		if len(a) != len(b) do return engine_refuse(.Pin)
		for offset := 0; offset < len(a); {
			force := offset != 0 && offset % (SOURCE_VALID_POLL_BYTES / 2) == 0
			if out := read_check(c, 1, force); engine_bad(out) do return out
			end := offset + min(SOURCE_COPY_COMPARE_CHUNK / 2, len(a) - offset)
			if a[offset:end] != b[offset:end] do return engine_refuse(.Pin)
			offset = end
		}
		if len(a) != 0 do return read_tick(c, 0)
	} else {
		if a != b do return engine_refuse(.Pin)
	}
	return engine_ok()
}

@(private = "file")
source_valid_description :: proc(a, b: ^dd.Bundle, $checked: bool, c: ^Read_Checks) -> Engine_Outcome {
	if a.build_digest != b.build_digest do return engine_refuse(.Pin)
	if out := source_valid_equal(a.version, b.version, checked, c); engine_bad(out) do return out
	if a.build_number != b.build_number do return engine_refuse(.Pin)
	for m, i in a.members {
		n := b.members[i]
		if out := source_valid_equal(m.name, n.name, checked, c); engine_bad(out) do return out
		if m.kind != n.kind || m.role != n.role || m.mode != n.mode || m.length != n.length || m.digest != n.digest {
			return engine_refuse(.Pin)
		}
	}
	if a.tree_digest != b.tree_digest do return engine_refuse(.Pin)
	return engine_ok()
}

@(private)
source_copy_source_valid_impl :: proc(
	o: ^Source_Copy_Owner, r: Source_Copy_Request, source: ^local.Release_Source, $checked: bool, c: ^Read_Checks,
) -> Engine_Outcome {
	when checked {
		if c == nil || c.failure == nil || c.stopped || c.checking || engine_bad(c.failure^) {
			return engine_refuse(.Authority)
		}
	}
	if source == nil || r.stage == nil do return engine_refuse(.Pin)
	when checked {
		if c.boundary != r.boundary do return engine_refuse(.Authority)
		if out := source_valid_description(&source.description, r.stage, checked, c); engine_bad(out) do return out
	} else {
		if source.description != r.stage^ do return engine_refuse(.Pin)
	}
	if r.build.generation == {} || r.build.digest == {} || r.bundle.generation == {} || r.bundle.digest == {} ||
	   source.build != r.build || source.bundle != r.bundle || r.stage.build_digest != r.build.digest ||
	   r.stage.tree_digest == {} || source.target != local.RELEASE_SOURCE_TARGET ||
	   len(r.revision) != len(source.revision) || string(source.revision[:]) != r.revision {
		return engine_refuse(.Pin)
	}
	for slot in Source_Copy_Slot {
		if slot <= .App do continue
		i := int(slot) - int(Source_Copy_Slot.App) - 1
		m, bytes := r.stage.members[i], source.files[i]
		spec := held_tree_spec(source_copy_tree_slot(slot))
		kind: dd.Member_Kind
		switch spec.kind {
		case .Directory: kind = .Directory
		case .Plist: kind = .Plist
		case .Icon: kind = .Icon
		case .Executable: kind = .Executable
		case .Invalid, .Seal, .Ticket: return engine_refuse(.Membership)
		}
		if m.name != spec.path || m.kind != kind || m.role != spec.role || m.mode != spec.mode {
			return engine_refuse(.Membership)
		}
		if m.kind == .Directory {
			if bytes != nil || m.length != 0 || m.digest != {} do return engine_refuse(.Membership)
			continue
		}
		if m.length == 0 || m.length > held_tree_limit(spec.kind) || u64(len(bytes)) != m.length {
			return engine_refuse(.Bounds)
		}
		if m.digest == {} do return engine_refuse(.Pin)
		if out := source_valid_content(o, r, m, bytes, checked, c); engine_bad(out) do return out
	}
	return engine_ok()
}
