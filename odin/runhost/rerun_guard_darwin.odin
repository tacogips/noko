#+build darwin
package runhost

// Owner side of `noko workflow serve --rerun` and `--lineage`
// (docs/migration/noko-graphql-rerun.md). A guarded derive is the CLI derive
// with three differences, all made under the exclusive store token.
//
//   1. owner.lock must already exist. A guarded call never creates it.
//   2. The admit callback is asked once, after both child names were seen free
//      and immediately before the first reservation in publish_child. It gets
//      plain values of what the owner observed. A refusal creates nothing.
//   3. After the owner is released the child is read back once through the
//      confirmed lineage reader. It must show the sealed lineage, the child
//      head after drive and the terminal the drive reported.
//
// This package imports neither controlsession nor GraphQL. The callback is the
// only link. CLI callers pass no guard and see no behavior change.

import rs "../runstate"
import tr "../typedrun"
import "core:mem"

Rerun_Observed :: struct {
	parent, child, revision: u64,
	step:                    string, // borrowed from the request
	grant:                   [32]u8,
	source_verified:         bool,
	child_free:              bool,
}

// Lifetime is rechecked without invoking admission a second time.
Rerun_Live_Proc :: #type proc(ctx: rawptr) -> bool

Rerun_Prefix_Request :: struct {
	facts: tr.Rerun_Facts,
	revision, recovery_root: u64,
	request_grant: [32]u8,
	live: Rerun_Live_Proc,
}

Rerun_Admit_Proc :: #type proc(ctx: rawptr, observed: Rerun_Observed) -> bool

// Borrows its callback context for one synchronous call.
Rerun_Guard :: struct {
	admit:      Rerun_Admit_Proc,
	admit_ctx:  rawptr,
	// Typed hosts only. The parent must carry this record and the child gets it.
	identity:   ^Identity_Record,
	prefix: Maybe(Rerun_Prefix_Request),
	// Only a succeeded child is confirmed by default. rerunSession also
	// accepts a failed or cancelled one.
	accept_unsuccessful: bool,
	observed:   Rerun_Observed,
	asked:      int, // admit callbacks started
	admissions: int, // admit callbacks that said yes
}

Rerun_Outcome :: enum u8 {
	Confirmed, // published, settled as accepted and confirmed by a fresh read
	Refused, // denied or stale, nothing was created by this caller
	Unavailable, // busy or missing owner, nothing was created
	Failed, // anything else, durable names may exist
}

Rerun_Result :: struct {
	outcome:  Rerun_Outcome,
	published: bool,
	child:    u64,
	revision: u64, // revision of the parent head the child was derived from
	terminal: tr.Terminal, // of the child, set only when Confirmed
}

// Called by publish_child. True without a guard.
@(private)
rerun_guard_admit :: proc(s: ^Session) -> bool {
	g := s.rguard
	if g == nil { return true }
	if g.admit == nil || g.asked != 0 { return false }
	if p, typed := g.prefix.?; typed {
		if p.live == nil || !p.live(g.admit_ctx) || p.request_grant != g.observed.grant ||
		   s.has_grant || s.binding_fp != grant_fingerprint(false, {}) {
			return false
		}
	}
	g.asked += 1
	g.observed.child_free = true
	if g.identity != nil && (!identity_matches(s.req.root, g.observed.parent, g.identity) ||
	   !identity_compatible(s.root_fd, s.device, g.identity)) { return false }
	if !g.admit(g.admit_ctx, g.observed) { return false }
	g.admissions += 1
	return true
}

// Build the typed request through the CLI parser, so no second grammar exists.
// All strings borrow argv. The complete fixture grant is required.
rerun_request :: proc(parent, child, root, step: string, grant: []string) -> (Derive_Request, bool) {
	if len(grant) == 0 || len(grant) > MAX_RERUN_GRANT_TOKENS { return {}, false }
	tail: [8 + MAX_RERUN_GRANT_TOKENS]string
	tail[0], tail[1], tail[2], tail[3] = "--store", root, "--run-id", child
	tail[4], tail[5], tail[6], tail[7] = "--from-run", parent, "--from-step", step
	copy(tail[8:], grant)
	args, kind := parse_rerun(tail[:8 + len(grant)])
	if kind != .Ok || !args.has_grant { return {}, false }
	return Derive_Request{root = args.root, parent = args.parent, child = args.child, step_id = args.step_id, has_grant = true, grant = args.grant}, true
}

@(private)
rerun_class :: proc(out: ^Report) -> Rerun_Outcome {
	if out.kind != .Error { return .Failed }
	code := report_code(out)
	switch code {
	case "denied", "usage":
		return .Refused
	}
	if len(code) >= 6 && code[:6] == "rerun_" { return .Refused }
	if len(code) >= 4 && code[:4] == "busy" { return .Unavailable }
	if len(code) >= 7 && code[:7] == "missing" { return .Unavailable }
	return .Failed
}

// The terminal a guard may confirm. The exit code must be the one the cause
// produces, so an inconsistent report claims nothing.
@(private)
rerun_terminal :: proc "contextless" (cause: rs.Cause, code: int, accept_unsuccessful: bool) -> tr.Terminal {
	#partial switch cause {
	case .Succeeded:
		if code == 0 { return .Succeeded }
	case .Failed:
		if accept_unsuccessful && code == 1 { return .Failed }
	case .Cancelled:
		if accept_unsuccessful && code == 130 { return .Cancelled }
	}
	return .Missing
}

// The child must read back as exactly the committed and driven result. One
// projection answers every comparison. The sealed bytes cover the parent head,
// definitions, selection, ordered deliveries and budget.
@(private)
rerun_agrees :: proc(root: string, result: ^Derive_Outcome, done: ^Derive_Final, p: ^Lineage_Projection) -> bool {
	if lineage_project(root, result.child, p) != .None { return false }
	l := &p.l
	manifest, encoded := lineage_encode(l^)
	return encoded && manifest == done.manifest && l.parent == result.parent && l.child == result.child &&
		l.revision == result.revision && l.chain == result.chain && l.definition == result.definition &&
		l.parent_definition == result.definition && l.step == result.step && l.count == result.count &&
		l.limit == result.limit && l.kind == result.kind && l.form == result.form &&
		done.head.identity.run_id == result.child && p.child_revision == done.head.revision &&
		p.child_chain == done.head.digest && p.terminal == done.cause
}

// The one typed guarded derive. Never retries and never removes a name. After
// the admit callback said yes every non-confirmed result is Failed, because
// durable effects are possible even when published is false.
rerun_execute :: proc(req: Derive_Request, guard: ^Rerun_Guard, platform: Platform, a: mem.Allocator) -> Rerun_Result {
	if guard == nil || guard.admit == nil || !req.has_grant || !derive_request_ok(req) { return {outcome = .Failed} }
	out: Report
	result, rerr := new(Derive_Outcome, a)
	proj, perr := new(Lineage_Projection, a)
	defer {
		if result != nil {
			result^ = {}
			free(result, a)
		}
		if proj != nil {
			proj^ = {}
			free(proj, a)
		}
	}
	if rerr != nil || perr != nil { return {outcome = .Failed} }
	done: Derive_Final
	code := rerun_derive_with(req, guard, platform, a, &out, result, &done)
	res := Rerun_Result{published = result.published, child = req.child, revision = result.revision}
	if !result.published {
		res.outcome = rerun_class(&out)
		// An admitted attempt may have left names. Only a pre-admission refusal is clean.
		if guard.admissions != 0 { res.outcome = .Failed }
		return res
	}
	// The owner is released. published stays true when confirmation fails.
	terminal := rerun_terminal(done.cause, code, guard.accept_unsuccessful)
	if guard.identity != nil && !identity_matches(req.root, result.child, guard.identity) {
		res.outcome = .Failed
		return res
	}
	if terminal == .Missing || !rerun_agrees(req.root, result, &done, proj) {
		res.outcome = .Failed
		return res
	}
	res.outcome, res.terminal = .Confirmed, terminal
	return res
}

// The confirmed lineage object of the child as compact JSON, exactly the
// value under "lineage" of `noko session lineage ID --store ROOT --output json`.
// The returned bytes belong to the caller allocator.
rerun_lineage_json :: proc(root: string, id: u64, a: mem.Allocator) -> (body: []u8, ok: bool) {
	if !root_spelling_ok(root) || id == 0 { return nil, false }
	p, perr := new(Lineage_Projection, a)
	storage, serr := make([]u8, LINEAGE_REPORT_BYTES, a)
	defer {
		if p != nil {
			p^ = {}
			free(p, a)
		}
		if serr == nil { delete(storage, a) }
	}
	if perr != nil || serr != nil { return nil, false }
	if lineage_project(root, id, p) != .None { return nil, false }
	b := Builder{buf = storage, ok = true}
	bput_lineage(&b, p)
	if !b.ok { return nil, false }
	out, oerr := make([]u8, b.n, a)
	if oerr != nil { return nil, false }
	copy(out, storage[:b.n])
	return out, true
}
