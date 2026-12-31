#+build darwin
package runhost

// Typed read-only entry to the model inspect path. It runs the same validated
// snapshot as `noko workflow model inspect` (binding identity, policy digest,
// manifest commitment, source digest, durable plan, history decode and the
// committed-prefix anchor check) and hands it to a sink instead of rendering
// JSON. Only public identifiers are reachable through the accessors. Digests,
// the request history, paths and the source never leave this file.
//
// The snapshot borrows the plan and history storage. It is valid only inside
// the sink and a sink must copy every string it keeps.

import fr "../flowrun"
import ms "../modelswitch"
import rs "../runstate"
import "core:mem"

Model_Snapshot :: struct {
	ctx:      rawptr, // opaque
	plan:     rawptr, // opaque
	mask:     ms.Mask,
	id:       u64,
	revision: u64,
	terminal: bool,
	origin: rs.Identity,
}

Inspect_Sink :: #type proc(ctx: rawptr, snap: ^Model_Snapshot) -> bool

// One public choice. Strings borrow the snapshot. v2 snapshots have the fixed
// adapter label and no profile or effort.
Model_Choice :: struct {
	adapter:     string,
	model:       string,
	profile:     string,
	has_profile: bool,
	effort:      string,
	has_effort:  bool,
}

Step_Model :: struct {
	step:        string,
	desired:     Model_Choice,
	has_last:    bool,
	last:        Model_Choice,
	dispatches:  u64,
}

// One inspect with a sink. False for every refusal, which matches the refusals
// of the CLI. The allocator holds the plan and the history context only.
model_inspect :: proc(root: string, run_id: u64, a: mem.Allocator, sink: Inspect_Sink, sink_ctx: rawptr) -> bool {
	if sink == nil {
		return false
	}
	req := Request{op = .Model_Inspect, root = root, run_id = run_id}
	out: Report
	model_operation(req, a, &out, sink, sink_ctx)
	return out.kind == .Model_Report
}

// Inspection clients never acquire the model writer lock or resync history.
model_inspect_read :: proc(root: string, run_id: u64, a: mem.Allocator, sink: Inspect_Sink, sink_ctx: rawptr) -> bool {
	if sink == nil {return false}
	req := Request{op = .Model_Inspect, root = root, run_id = run_id}
	out: Report
	model_operation(req, a, &out, sink, sink_ctx, read_only = true)
	return out.kind == .Model_Report
}

snapshot_origin :: proc(s: ^Model_Snapshot) -> rs.Identity {return s.origin}

@(private)
snap_ctx :: proc(s: ^Model_Snapshot) -> ^Model_Ctx {
	return cast(^Model_Ctx)s.ctx
}

snapshot_id :: proc(s: ^Model_Snapshot) -> u64 { return s.id }
snapshot_journal_revision :: proc(s: ^Model_Snapshot) -> u64 { return s.revision }
snapshot_terminal :: proc(s: ^Model_Snapshot) -> bool { return s.terminal }

// Accepted history rows, independent of the journal head.
snapshot_model_revision :: proc(s: ^Model_Snapshot) -> u64 {
	return u64(snap_ctx(s).hist.count)
}

snapshot_profile_mode :: proc(s: ^Model_Snapshot) -> bool {
	return snap_ctx(s).profile
}

@(private)
choice_of :: proc(c: ^Model_Ctx, t: ms.Target) -> (Model_Choice, bool) {
	if !c.profile {
		if t != .Base && t != .Alternate {
			return {}, false
		}
		model := manifest_model(&c.manifest, t)
		return Model_Choice{adapter = adapter_name(.Claude_Code), model = model}, len(model) > 0
	}
	id, ok := ms.catalog_profile(c.pmanifest.catalog, t)
	spec, sok := ms.profile_spec(id)
	model, mok := profile_view_model(c, int(t))
	if !ok || !sok || !mok {
		return {}, false
	}
	return Model_Choice{
		adapter = adapter_name(spec.adapter), model = model,
		profile = spec.id, has_profile = true,
		effort = effort_name(spec.effort), has_effort = true,
	}, true
}

// The default of the sealed set. Base for v2, the catalog default for v3.
snapshot_default :: proc(s: ^Model_Snapshot) -> (Model_Choice, bool) {
	c := snap_ctx(s)
	if !c.profile {
		return choice_of(c, .Base)
	}
	t, ok := ms.catalog_target(c.pmanifest.catalog, c.pmanifest.catalog.default)
	if !ok {
		return {}, false
	}
	return choice_of(c, t)
}

snapshot_choice_count :: proc(s: ^Model_Snapshot) -> int {
	c := snap_ctx(s)
	return int(c.pmanifest.catalog.count) if c.profile else 2
}

// Choice i in inspect order: base then alternate, or catalog order.
snapshot_choice_at :: proc(s: ^Model_Snapshot, i: int) -> (Model_Choice, bool) {
	if i < 0 || i >= snapshot_choice_count(s) {
		return {}, false
	}
	return choice_of(snap_ctx(s), ms.Target(i))
}

snapshot_step_count :: proc(s: ^Model_Snapshot) -> int {
	plan := cast(^fr.Plan)s.plan
	n := 0
	for i in 0 ..< plan.n_steps {
		if ms.mask_has(s.mask, u32(i)) {
			n += 1
		}
	}
	return n
}

// The i-th agent step in plan order with desired and last dispatched choices.
snapshot_step_at :: proc(s: ^Model_Snapshot, index: int) -> (Step_Model, bool) {
	c := snap_ctx(s)
	plan := cast(^fr.Plan)s.plan
	seen := 0
	for i in 0 ..< plan.n_steps {
		step := u32(i)
		if !ms.mask_has(s.mask, step) {
			continue
		}
		if seen != index {
			seen += 1
			continue
		}
		scratch: [rs.MAX_REVISION]u64
		ds := step_dispatches(c, step, scratch[:])
		out := Step_Model{step = fr.plan_step_id(plan, step), dispatches = u64(len(ds))}
		ok: bool
		out.desired, ok = choice_of(c, ms.desired(c.hist, step))
		if !ok {
			return {}, false
		}
		if len(ds) > 0 {
			out.last, ok = choice_of(c, ms.choose(c.hist, step, ds[len(ds) - 1]))
			if !ok {
				return {}, false
			}
			out.has_last = true
		}
		return out, true
	}
	return {}, false
}
