package main

// ITF replay for odin/planhost/model.qnt. Every step drives the actual
// production decision with decoded inputs only: fixture name, surface
// label, and profile. The surface label is recorded, never branched
// on, because production open is the same decision on all four
// surfaces. Observables are computed from the returned
// plan/view/diagnostic: ordinal edge rows and step-node projection
// encoded from the checked View, the digest identity tag checked
// against independently computed SHA-256 framing for BOTH revision
// (the fixture bytes) and instance ("noko-instance-1" || revision ||
// be32(0)), the diagnostic classification, and — for the "run" op —
// the real local.execute boundary: a counting driver records every
// agent start and copies the projected prompt (slot.effect.input,
// never the original job input) before completing it once. Expected
// fields are decoded separately and compared; they never populate
// actual state.

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import fp "../../flowplan"
import local "../../flowplan/local"
import fr "../../flowrun"
import ph ".."
import q "../../../vendor/raven/quint-odin"

FIELDS := [?]string{"op", "surf", "fix", "prof", "plan", "published", "diag", "hasRelated", "entry", "edges", "stepNodes", "nodeUses", "maxIssues", "revTag", "dispatches", "prompt"}

Action :: struct { op, surf, fix, prof: string }
Expected :: struct {
	surf, fix, prof, plan, diag, edges, step_nodes, node_uses, rev_tag, prompt: string,
	published, has_related: bool,
	entry, max_issues, dispatches: i64,
}
Run_Counter :: struct {
	starts: int,
	p_buf:  [256]u8,
	p_n:    int,
}

State :: struct {
	owner:    fp.Plan,
	observed: Expected,
	e_buf:   [256]u8,
	s_buf:   [256]u8,
	u_buf:   [256]u8,
	rc:      Run_Counter,
}

FANOUT :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
AGENT :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"x","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"x"}}]}`
BAD :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":3}}}]}`
DUP :: `{"format":"noko-local-v1","id":"demo","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

// Reversed branch declaration order: otherwise (fallback) declared
// before the equality branch. The checked projection must emit edges
// in authored ordinal order (0>2 then 0>1), as probed from production.
REVBRANCH :: `{"format":"noko-local-v1","id":"r","entryStepId":"a","nodes":[{"id":"n","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"n"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"c","otherwise":true}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b","equals":"go"}}]}`

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	v.op = q.expect_string(q.field_value(row, "op")) or_return
	v.surf = q.expect_string(q.field_value(row, "surf")) or_return
	v.fix = q.expect_string(q.field_value(row, "fix")) or_return
	v.prof = q.expect_string(q.field_value(row, "prof")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	v.surf = q.expect_string(q.field_value(row, "surf")) or_return
	v.fix = q.expect_string(q.field_value(row, "fix")) or_return
	v.prof = q.expect_string(q.field_value(row, "prof")) or_return
	v.plan = q.expect_string(q.field_value(row, "plan")) or_return
	v.diag = q.expect_string(q.field_value(row, "diag")) or_return
	v.edges = q.expect_string(q.field_value(row, "edges")) or_return
	v.step_nodes = q.expect_string(q.field_value(row, "stepNodes")) or_return
	v.node_uses = q.expect_string(q.field_value(row, "nodeUses")) or_return
	v.rev_tag = q.expect_string(q.field_value(row, "revTag")) or_return
	v.published = q.expect_bool(q.field_value(row, "published")) or_return
	v.has_related = q.expect_bool(q.field_value(row, "hasRelated")) or_return
	v.entry = q.expect_int(q.field_value(row, "entry"), i64) or_return
	v.max_issues = q.expect_int(q.field_value(row, "maxIssues"), i64) or_return
	v.dispatches = q.expect_int(q.field_value(row, "dispatches"), i64) or_return
	v.prompt = q.expect_string(q.field_value(row, "prompt")) or_return
	return
}

fixture_bytes :: proc(fix: string) -> []u8 {
	switch fix {
	case "fanout": return transmute([]u8)string(FANOUT)
	case "agent":  return transmute([]u8)string(AGENT)
	case "bad":    return transmute([]u8)string(BAD)
	case "dup":    return transmute([]u8)string(DUP)
	case "revbranch": return transmute([]u8)string(REVBRANCH)
	}
	return nil
}

classify :: proc(d: fp.Diagnostic) -> (string, bool) {
	if d.code == .Invalid_Value && d.phase == .Schema { return "schemaInvalidValue", true }
	if d.code == .Duplicate_Key { return "duplicateKey", true }
	if d.code == .Denied && d.denial == .Agent { return "deniedAgent", true }
	return "", false
}

// Encode rows into caller-stable fixed buffers owned by State. The
// driver compares observables immediately after each step, and these
// buffers are never reallocated or aliased with scratch memory.
put_u32 :: proc(buf: []u8, pos: ^int, v: u32) {
	tmp: [10]u8
	n := len(tmp)
	x := v
	for {
		n -= 1
		tmp[n] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	copy(buf[pos^:], tmp[n:])
	pos^ += len(tmp) - n
}

fill_from_view :: proc(s: ^State, view: ^ph.View, fix: string) -> bool {
	v := &s.observed
	v.entry = i64(view.entry)
	v.max_issues = i64(view.max_issues)
	{
		pos := 0
		for i in 0 ..< view.edge_count {
			if i > 0 { s.e_buf[pos] = ','; pos += 1 }
			put_u32(s.e_buf[:], &pos, view.edge_from[i])
			s.e_buf[pos] = '>'; pos += 1
			put_u32(s.e_buf[:], &pos, view.edge_to[i])
		}
		v.edges = string(s.e_buf[:pos])
	}
	{
		pos := 0
		for i in 0 ..< view.step_count {
			if i > 0 { s.s_buf[pos] = ','; pos += 1 }
			put_u32(s.s_buf[:], &pos, view.step_node[i])
		}
		v.step_nodes = string(s.s_buf[:pos])
	}
	{
		pos := 0
		for i in 0 ..< view.node_count {
			if i > 0 { s.u_buf[pos] = ','; pos += 1 }
			put_u32(s.u_buf[:], &pos, view.node_steps[i])
		}
		v.node_uses = string(s.u_buf[:pos])
	}
	// Identity: revision must equal the independently computed SHA-256
	// of the exact fixture bytes, and instance must equal the
	// flowplan framing SHA-256("noko-instance-1" || revision ||
	// be32(0)), computed here from the independent revision. The tag
	// records which fixture matched both digests.
	ctx: sha2.Context_256
	want_rev: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, fixture_bytes(fix))
	sha2.final(&ctx, want_rev[:])
	ictx: sha2.Context_256
	want_inst: [32]u8
	sha2.init_256(&ictx)
	sha2.update(&ictx, transmute([]u8)string("noko-instance-1"))
	sha2.update(&ictx, want_rev[:])
	sha2.update(&ictx, transmute([]u8)string("\x00\x00\x00\x00"))
	sha2.final(&ictx, want_inst[:])
	v.rev_tag = fix if view.revision == want_rev && view.instance == want_inst else "wrong"
	return true
}

run_now :: proc(ctx: rawptr) -> u64 { return 0 }

run_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
	rc := (^Run_Counter)(ctx)
	rc.starts += 1
	rc.p_n = copy(rc.p_buf[:], transmute([]u8)slot.effect.input)
	local.complete(slot, .Ok, transmute([]u8)string("green"))
	return true
}

run_join :: proc(ctx: rawptr, slot: ^local.Slot) {}

apply_init :: proc(s: ^State, a: Action) -> bool {
	fp.release(&s.owner)
	s.observed = {entry = -1}
	return a.op == "init"
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	v := &s.observed
	switch a.op {
	case "open":
		if s.owner != nil { return false }
		bytes := fixture_bytes(a.fix)
		if bytes == nil { return false }
		switch a.surf {
		case "validate", "inspect", "serve", "run":
		case: return false
		}
		if a.prof != "check" && a.prof != "nocheck" { return false }
		v^ = {entry = -1, surf = a.surf, fix = a.fix, prof = a.prof}
		plan, diag := ph.open(bytes, nil, ph.local_caps(a.prof == "check"), context.allocator)
		if diag.code != .None {
			tag, ok := classify(diag)
			if !ok || plan != nil { return false }
			v.diag = tag
			v.has_related = diag.has_related
			return true
		}
		if plan == nil { return false }
		s.owner = plan
		v.published = true
		v.plan = a.fix
		view: ph.View
		if ph.project(&s.owner, &view).code != .None { return false }
		return fill_from_view(s, &view, a.fix)
	case "run":
		if s.owner == nil { return false }
		// Reject inconsistent ITF actions before calling the local driver.
		if a.surf != "run" { return false }
		keep := v^
		s.rc = {}
		grant := fr.Grant{executable = "/bin/test", working_dir = "/tmp", home = "/tmp"}
		cfg := fr.Run_Config{run_id = 1, max_steps = 10, deadline_ms = 100}
		if keep.fix == "agent" { cfg.grant = &grant }
		driver := local.Driver{ctx = &s.rc, now_ms = run_now, start = run_start, join = run_join}
		res, ediag := local.execute(&s.owner, ph.local_caps(keep.prof == "check"), cfg, driver, nil, context.allocator)
		if ediag.code != .None { return false }
		ok := res.code == .None
		fr.run_result_release(&res)
		if !ok { return false }
		v^ = {entry = keep.entry, surf = a.surf, fix = keep.fix, prof = keep.prof,
			plan = keep.plan, published = keep.published, diag = keep.diag,
			has_related = keep.has_related, edges = keep.edges,
			step_nodes = keep.step_nodes, node_uses = keep.node_uses,
			max_issues = keep.max_issues, rev_tag = keep.rev_tag,
			dispatches = i64(s.rc.starts)}
		if s.rc.starts > 0 { v.prompt = string(s.rc.p_buf[:s.rc.p_n]) }
		return true
	case "project":
		if s.owner == nil { return false }
		keep := v^
		v^ = {entry = -1, surf = a.surf, fix = a.fix, prof = a.prof,
			plan = keep.plan, published = keep.published,
			dispatches = keep.dispatches, prompt = keep.prompt}
		view: ph.View
		if ph.project(&s.owner, &view).code != .None { return false }
		return fill_from_view(s, &view, a.fix)
	case "release":
		if s.owner == nil || a.surf != "" || a.fix != "" || a.prof != "" { return false }
		fp.release(&s.owner)
		if s.owner != nil { return false }
		v^ = {entry = -1}
		return true
	case:
		return false
	}
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	v := &s.observed
	ok := q.check_field(diffs, "surf", e.surf, v.surf)
	ok = q.check_field(diffs, "fix", e.fix, v.fix) && ok
	ok = q.check_field(diffs, "prof", e.prof, v.prof) && ok
	ok = q.check_field(diffs, "plan", e.plan, v.plan) && ok
	ok = q.check_field(diffs, "published", e.published, v.published) && ok
	ok = q.check_field(diffs, "diag", e.diag, v.diag) && ok
	ok = q.check_field(diffs, "hasRelated", e.has_related, v.has_related) && ok
	ok = q.check_field(diffs, "entry", e.entry, v.entry) && ok
	ok = q.check_field(diffs, "edges", e.edges, v.edges) && ok
	ok = q.check_field(diffs, "stepNodes", e.step_nodes, v.step_nodes) && ok
	ok = q.check_field(diffs, "nodeUses", e.node_uses, v.node_uses) && ok
	ok = q.check_field(diffs, "maxIssues", e.max_issues, v.max_issues) && ok
	ok = q.check_field(diffs, "revTag", e.rev_tag, v.rev_tag) && ok
	ok = q.check_field(diffs, "dispatches", e.dispatches, v.dispatches) && ok
	return q.check_field(diffs, "prompt", e.prompt, v.prompt) && ok
}

cleanup :: proc(s: ^State) { fp.release(&s.owner) }
action_name :: proc(a: Action) -> string { return a.op }

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name           = "planhost",
		decode_action  = decode_action,
		decode_expected = decode_expected,
		apply_init     = apply_init,
		apply_step     = apply_step,
		compare        = compare,
		action_name    = action_name,
		cleanup        = cleanup,
	}
	os.exit(q.run_cli(driver))
}
