#+build darwin
package imagenative

import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:mem"
import "core:slice"
import "core:sys/posix"

// An operation owns two fixed snapshot slots and the two local workspace
// duplicates. Keep the owner at one address until close. Returned snapshots
// borrow those slots through engine return and must be treated as immutable.
Source_Read_Owner :: struct {
	_address: ^Source_Read_Owner,
	_workspace, _store: local.Workspace,
	_baseline: ^local.Release_Baseline,
	_expected_arg: ^local.Release_Source_Expected,
	_expected: local.Release_Source_Expected,
	_stage: dd.Bundle,
	_grant: Engine_Grant,
	_deadline, _clock: u64,
	_allocator: mem.Allocator,
	_current: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome),
	_data: rawptr,
	_first, _second: local.Release_Source,
	_boundary: Engine_Boundary,
	_active: bool,
	_failure: Engine_Outcome,
}

@(private = "file")
source_read_expected_equal :: proc(a, b: ^local.Release_Source_Expected) -> bool {
	if a.workspace != b.workspace || a.metadata_owner != b.metadata_owner ||
	   a.source != b.source || a.toolchain != b.toolchain || a.build != b.build || a.bundle != b.bundle ||
	   a.tree != b.tree || a.icon != b.icon || a.source_digest != b.source_digest ||
	   a.toolchain_digest != b.toolchain_digest || a.version != b.version || a.revision != b.revision ||
	   a.soko_revision != b.soko_revision || a.target != b.target || a.build_number != b.build_number ||
	   a.minimum_build_number != b.minimum_build_number || a.dependencies != b.dependencies {
		return false
	}
	for role in dd.Role {
		if !slice.equal(a.arguments[role], b.arguments[role]) do return false
	}
	return true
}

@(private = "file")
source_read_failure :: proc(primary, cleanup: dd.Error) -> Engine_Outcome {
	if cleanup != .None || primary == .Recovery_Required do return {.Unknown, primary, cleanup}
	if primary == .IO || primary == .Allocation do return {.Failed, primary, .None}
	return engine_refuse(primary)
}

// The inherited descriptors stay with the host, which already verified their
// ancestry and the release parent. The projection must come from approval_project
// with independently pinned R, policy and stage. The caller supplies the
// independently inspected, authenticated baseline. The baseline, input,
// projection and their backing storage must stay live and immutable through
// close. The callback data and allocator must also stay live through close.
//
// current is the host's synchronous check of the already consumed boundary.
// It authenticates the peer, lease and retained originals, polls cancellation,
// and samples a bracketed monotonic clock under both deadlines. The owner
// checks its returned grant and time again; it never consumes an authorization.
source_read_open :: proc(owner: ^Source_Read_Owner, workspace_fd, store_fd: posix.FD,
                         projection: ^Approval_Projection, baseline: ^local.Release_Baseline, input: ^Engine_Input,
                         data: rawptr, current: proc(rawptr, Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome)) -> Engine_Outcome {
	if owner == nil || owner._address != nil || projection == nil || input == nil ||
	   input.source == nil || input.stage == nil || input.authority == nil || input.policy == nil ||
	   current == nil {
		return engine_refuse(.Authority)
	}
	r := &projection._source_request
	if _, err := approval_encode(nil, r^); err != .None do return engine_refuse(err)
	if _, checked := engine_input(input, .Produce); engine_bad(checked) do return checked
	if input.grant != projection.grant || input.authority^ != projection.authority ||
	   input.policy^ != projection.policy || input.stage^ != projection.stage || input.stage^ != r.stage ||
	   input.signing_text != projection.signing_text || input.signing_text != r.signing_text ||
	   input.asset != projection.asset || input.asset != r.asset || projection.parent != r.parent ||
	   !approval_request_grant(r, projection.authority.request.request, input.grant) {
		return engine_refuse(.Authority)
	}
	expected, err := approval_source_expected(projection)
	if err != .None do return engine_refuse(err)
	req := &input.authority.request
	if req.build != expected.build || req.bundle != expected.bundle || req.stage_tree != expected.tree ||
	   req.revision != expected.revision || req.target != expected.target ||
	   !source_read_expected_equal(&expected, input.source) {
		return engine_refuse(.Pin)
	}
	if baseline == nil do return engine_refuse(.Authority)
	if !local.baseline_equal(baseline, baseline) do return engine_refuse(.Identity)

	owner._address = owner
	owner._workspace, err = local.workspace_open(workspace_fd, expected.workspace.id)
	if err == .None do owner._store, err = local.workspace_open(store_fd, expected.metadata_owner.id)
	if err == .None do err = local.workspace_bind_stage_metadata(&owner._workspace, &owner._store)
	if err != .None {
		closed := source_read_close(owner)
		return source_read_failure(err, closed.cleanup)
	}
	// lifetime: the caller retains the immutable baseline until close.
	owner._baseline = baseline
	owner._expected_arg, owner._expected, owner._stage = input.source, expected, input.stage^
	owner._grant, owner._deadline, owner._allocator = input.grant, r.overall_deadline, input.allocator
	owner._current, owner._data = current, data
	owner._failure = engine_ok()
	return engine_ok()
}

source_read_close :: proc(owner: ^Source_Read_Owner) -> Engine_Outcome {
	if owner == nil || owner._address == nil do return engine_ok()
	if owner._address != owner do return engine_refuse(.Authority)
	if owner._active do return source_read_fence(owner, engine_refuse(.Authority))
	local.release_source_destroy(&owner._second)
	local.release_source_destroy(&owner._first)
	workspace_err := local.workspace_close(&owner._workspace)
	store_err := local.workspace_close(&owner._store)
	owner^ = {}
	if workspace_err != .None || store_err != .None {
		return {.Unknown, .None, workspace_err if workspace_err != .None else store_err}
	}
	return engine_ok()
}

@(private = "file")
source_read_fence :: proc(owner: ^Source_Read_Owner, failure: Engine_Outcome) -> Engine_Outcome {
	if !engine_bad(owner._failure) do owner._failure = failure
	return owner._failure
}

@(private = "file")
source_read_live :: proc(data: rawptr) -> dd.Error {
	owner := (^Source_Read_Owner)(data)
	if !engine_bad(owner._failure) {
		grant, now, checked := owner._current(owner._data, owner._boundary)
		if !engine_bad(checked) {
			if grant != owner._grant || now == 0 || now < owner._clock {
				checked = engine_refuse(.Authority)
			} else if now >= grant.deadline || now >= owner._deadline {
				checked = engine_refuse(.Timeout)
			} else {
				owner._clock = now
			}
		}
		if engine_bad(checked) do source_read_fence(owner, checked)
	}
	if !engine_bad(owner._failure) do return .None
	return engine_normalize(owner._failure).primary
}

@(private = "file")
source_read_locked :: proc(owner: ^Source_Read_Owner) -> (local.Release_Source, Engine_Outcome) {
	if source_read_live(owner) != .None do return {}, owner._failure
	// lifetime: deliverylocal calls this lease synchronously and retains no callback data.
	next, read := local.read_release_source(&owner._workspace, owner._expected,
	                                       {data = owner, current = source_read_live}, owner._allocator)
	if engine_bad(owner._failure) {
		local.release_source_destroy(&next)
		if owner._failure.cleanup == .None do owner._failure.cleanup = read.cleanup
		if owner._failure.cleanup != .None do owner._failure.status = .Unknown
		return {}, owner._failure
	}
	if read.decision != .Allow || read.publication != .Unchanged || read.primary != .None || read.cleanup != .None {
		local.release_source_destroy(&next)
		if read.decision == .Recovery_Required || read.publication == .Recovery_Required {
			return {}, {.Unknown, read.primary, read.cleanup}
		}
		primary := read.primary
		if primary == .None && read.cleanup == .None do primary = .Recovery_Required
		return {}, source_read_failure(primary, read.cleanup)
	}
	if source_read_live(owner) != .None {
		local.release_source_destroy(&next)
		return {}, owner._failure
	}
	if !local.baseline_matches(owner._baseline, &next) {
		local.release_source_destroy(&next)
		return {}, engine_refuse(.Identity)
	}
	return next, engine_ok()
}

@(private = "file")
source_read_matches_stage :: proc(owner: ^Source_Read_Owner, source: ^local.Release_Source) -> dd.Error {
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
		} else if u64(len(bytes)) != member.length || dd.digest_bytes(bytes) != member.digest ||
		          (member.kind == .Executable && !local.release_valid_image(bytes)) {
			return .Identity
		}
	}
	return .None
}

@(private = "file")
source_read_compare :: proc(first, next: ^local.Release_Source) -> dd.Error {
	if !local.release_source_same_continuity(first, next) do return .Identity
	for bytes, i in first.files {
		if !slice.equal(bytes, next.files[i]) do return .Stale
	}
	return .None
}

// Engine_Effects.read_source entry. A later read always compares against the
// original Build_Argv observation. A fault fences the owner until close.
source_read :: proc(data: rawptr, boundary: Engine_Boundary,
                    expected: ^local.Release_Source_Expected) -> (^local.Release_Source, Engine_Outcome) {
	owner := (^Source_Read_Owner)(data)
	if owner == nil || owner._address != owner do return nil, engine_refuse(.Authority)
	if engine_bad(owner._failure) do return nil, owner._failure
	if owner._active || boundary.grant != owner._grant || expected == nil ||
	   expected != owner._expected_arg || !source_read_expected_equal(expected, &owner._expected) {
		return nil, source_read_fence(owner, engine_refuse(.Authority))
	}
	first := boundary.step == .Build_Argv
	if (first && owner._first.allocator.procedure != nil) ||
	   (!first && (boundary.step != .Source_Recheck || owner._first.allocator.procedure == nil ||
	               owner._second.allocator.procedure != nil)) {
		return nil, source_read_fence(owner, engine_refuse(.Authority))
	}

	owner._active, owner._boundary = true, boundary
	defer owner._active = false
	next, checked := source_read_locked(owner)
	defer local.release_source_destroy(&next)
	if engine_bad(checked) do return nil, source_read_fence(owner, checked)
	if err := source_read_matches_stage(owner, &next); err != .None {
		return nil, source_read_fence(owner, engine_refuse(err))
	}
	slot := &owner._first if first else &owner._second
	if !first {
		if err := source_read_matches_stage(owner, &owner._first); err != .None {
			return nil, source_read_fence(owner, engine_refuse(err))
		}
		if err := source_read_compare(&owner._first, &next); err != .None {
			return nil, source_read_fence(owner, engine_refuse(err))
		}
	}
	if source_read_live(owner) != .None do return nil, owner._failure
	slot^ = next
	next = {}
	return slot, engine_ok()
}

// Validate the exact second pointer before using it at Private_Copy. The
// same gate is used by the final comparison after independent copy readback.
source_read_copy_gate :: proc(owner: ^Source_Read_Owner, boundary: Engine_Boundary,
                              source: ^local.Release_Source) -> Engine_Outcome {
	if owner == nil || owner._address != owner do return engine_refuse(.Authority)
	if engine_bad(owner._failure) do return owner._failure
	if owner._active || boundary.grant != owner._grant || boundary.step != .Private_Copy ||
	   owner._second.allocator.procedure == nil || source != &owner._second {
		return source_read_fence(owner, engine_refuse(.Authority))
	}
	owner._active, owner._boundary = true, boundary
	defer owner._active = false
	if source_read_live(owner) != .None do return owner._failure
	for item in ([?]^local.Release_Source{&owner._first, source}) {
		if err := source_read_matches_stage(owner, item); err != .None {
			return source_read_fence(owner, engine_refuse(err))
		}
	}
	if err := source_read_compare(&owner._first, source); err != .None {
		return source_read_fence(owner, engine_refuse(err))
	}
	if source_read_live(owner) != .None do return owner._failure
	return engine_ok()
}

// After copy readback, reobserve the named original under a fresh work lock.
// The temporary read is always destroyed and never replaces either snapshot.
source_read_final :: proc(owner: ^Source_Read_Owner, boundary: Engine_Boundary,
                          source: ^local.Release_Source) -> Engine_Outcome {
	if checked := source_read_copy_gate(owner, boundary, source); engine_bad(checked) do return checked
	owner._active = true
	defer owner._active = false
	next, checked := source_read_locked(owner)
	defer local.release_source_destroy(&next)
	if engine_bad(checked) do return source_read_fence(owner, checked)
	if err := source_read_matches_stage(owner, &next); err != .None {
		return source_read_fence(owner, engine_refuse(err))
	}
	if err := source_read_compare(&owner._first, &next); err != .None {
		return source_read_fence(owner, engine_refuse(err))
	}
	if source_read_live(owner) != .None do return owner._failure
	return engine_ok()
}
