#+test
package planhost

// Independent Terra tests (stage `test`): allocation-failure sweep over
// the production `open`, related-location preservation, strict rejection
// of unversioned bytes, oversize equivalence with the synthesized limit,
// projection idempotence, owner independence, and the Lean boundary
// vectors pinned in proofs/Planhost.lean (section 6) against native
// constants. These exercise production `open`/`project`/`describe`
// directly; CLI-surface behavior lives in cli/terra_cli_test.odin and
// the differential script in tests/check.py.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import fp "../flowplan"

DUP :: `{"format":"noko-local-v1","id":"demo","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

BAD :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":3}}}]}`

UNVERSIONED :: `{"id":"w","nodes":[{"id":"A"}]}`

@(test)
test_open_allocation_failures_leave_no_owner :: proc(t: ^testing.T) {
	Audit :: struct { attempts, fail_at, live: int }
	proc_audit :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
		old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		a := (^Audit)(data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed {
			a.attempts += 1
			if a.attempts == a.fail_at { return nil, .Out_Of_Memory }
		}
		result, err := runtime.heap_allocator_proc(nil, mode, size, alignment, old_memory, old_size, loc)
		if err == nil {
			if mode == .Alloc || mode == .Alloc_Non_Zeroed { a.live += 1 }
			if mode == .Free && old_memory != nil { a.live -= 1 }
		}
		return result, err
	}
	baseline: Audit
	a := mem.Allocator{procedure = proc_audit, data = &baseline}
	plan, diag := open(transmute([]u8)string(FANOUT), nil, local_caps(false), a)
	if !testing.expect(t, plan != nil && diag.code == .None) { return }
	fp.release(&plan)
	testing.expect_value(t, baseline.live, 0)
	testing.expect(t, baseline.attempts > 0)
	for fail_at in 1 ..= baseline.attempts {
		state := Audit{fail_at = fail_at}
		allocator := mem.Allocator{procedure = proc_audit, data = &state}
		failed, fdiag := open(transmute([]u8)string(FANOUT), nil, local_caps(false), allocator)
		testing.expect(t, failed == nil)
		testing.expect_value(t, fdiag.code, fp.Code.Out_Of_Memory)
		_, is_static := static_code(fdiag)
		testing.expect(t, is_static)
		fp.release(&failed)
		testing.expect_value(t, state.live, 0)
	}
}

@(test)
test_open_duplicate_key_preserves_related_location :: proc(t: ^testing.T) {
	plan, diag := open(transmute([]u8)string(DUP), nil, local_caps(false), context.allocator)
	testing.expect(t, plan == nil)
	testing.expect_value(t, diag.code, fp.Code.Duplicate_Key)
	testing.expect(t, diag.has_related)
	testing.expect(t, diag.related.offset < diag.at.offset)
	buf: [8192]u8
	n, ok := describe(diag, buf[:])
	testing.expect(t, ok)
	testing.expect(t, strings.contains(string(buf[:n]), " related=$.id@"))
}

@(test)
test_open_schema_fault_exact_text :: proc(t: ^testing.T) {
	plan, diag := open(transmute([]u8)string(BAD), nil, local_caps(false), context.allocator)
	testing.expect(t, plan == nil)
	testing.expect_value(t, diag.phase, fp.Phase.Schema)
	testing.expect_value(t, diag.code, fp.Code.Invalid_Value)
	testing.expect(t, !diag.has_related)
	buf: [8192]u8
	n, ok := describe(diag, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(buf[:n]), "Schema Invalid_Value None $.transitions[0].target.fanoutDecl.concurrency@398")
}

@(test)
test_open_unversioned_rejected_in_strict_decision :: proc(t: ^testing.T) {
	// open is the strict decision: unversioned bytes never preview here.
	plan, diag := open(transmute([]u8)string(UNVERSIONED), nil, local_caps(false), context.allocator)
	testing.expect(t, plan == nil)
	testing.expect_value(t, diag.code, fp.Code.Missing_Field)
	buf: [8192]u8
	n, ok := describe(diag, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(buf[:n]), "Schema Missing_Field None $.format@30")
}

@(test)
test_open_oversize_matches_synthesized_limit :: proc(t: ^testing.T) {
	big := make([]u8, (1 << 20) + 1, context.temp_allocator)
	copy(big, transmute([]u8)string(`{"format":"noko-local-v1"}`))
	plan, diag := open(big, nil, local_caps(false), context.allocator)
	testing.expect(t, plan == nil)
	want := limit_diagnostic()
	testing.expect_value(t, diag.code, want.code)
	testing.expect_value(t, diag.phase, want.phase)
	testing.expect_value(t, diag.at.offset, want.at.offset)
}

@(test)
test_project_is_idempotent_and_owners_independent :: proc(t: ^testing.T) {
	p1, d1 := open(transmute([]u8)string(FANOUT), nil, local_caps(false), context.allocator)
	testing.expect_value(t, d1.code, fp.Code.None)
	p2, d2 := open(transmute([]u8)string(FANOUT), nil, local_caps(true), context.allocator)
	testing.expect_value(t, d2.code, fp.Code.None)
	v1, v1b, v2: View
	testing.expect_value(t, project(&p1, &v1).code, fp.Code.None)
	testing.expect_value(t, project(&p1, &v1b).code, fp.Code.None)
	testing.expect_value(t, v1b, v1)
	// Releasing one owner must not disturb the other admitted owner.
	fp.release(&p1)
	testing.expect_value(t, project(&p2, &v2).code, fp.Code.None)
	testing.expect_value(t, v2, v1)
	// A released handle fails closed.
	fp.release(&p2)
	v3: View
	v3.edge_count = 7
	testing.expect_value(t, project(&p2, &v3).code, fp.Code.Internal)
	testing.expect_value(t, v3.edge_count, 0)
}

@(test)
test_lean_boundary_vectors_native :: proc(t: ^testing.T) {
	// Constants shared with proofs/Planhost.lean section 1/6. The Lean
	// kernel decides the same numbers; a drift on either side fails here
	// or in `raven lean prove` (run by check.py).
	testing.expect_value(t, MAX_NODES, 128)
	testing.expect_value(t, MAX_STEPS, 128)
	testing.expect_value(t, MAX_EDGES, 256)
	testing.expect_value(t, MAX_PAIRS, 512)
	testing.expect(t, size_of(View) <= 32 * 1024)
	// hex32: exact-fit writes, short destinations write nothing.
	out: [65]u8
	out[0] = 0xaa
	v: [32]u8
	for i in 0 ..< 32 { v[i] = u8(i) }
	testing.expect(t, !hex32(out[:63], v))
	testing.expect_value(t, out[0], 0xaa)
	testing.expect(t, hex32(out[:64], v))
	testing.expect_value(t, string(out[:16]), "0001020304050607")
	// describe: zero diagnostic is empty success at any capacity.
	dn, dok := describe({}, out[:0])
	testing.expect(t, dok && dn == 0)
	// static precedence mirrors Lean strict reporting: only OOM/Internal.
	c, ok := static_code({code = .Internal, phase = .Execution})
	testing.expect(t, ok)
	testing.expect_value(t, c, fp.Code.Internal)
	_, ok2 := static_code({code = .Denied, denial = .Agent, phase = .Admission})
	testing.expect_value(t, ok2, false)
	// local_caps: the single variable bit is agent permission.
	testing.expect(t, !local_caps(false).agent && local_caps(true).agent)
	testing.expect_value(t, local_caps(false).roles, local_caps(true).roles)
}
