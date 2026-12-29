#+build darwin
package runhost

// CLI side of a derived run. `noko workflow rerun` drives rerun_derive and
// prints one redacted report. `noko session lineage` reopens a committed child
// and prints the same lineage values read-only. Both go through one projection
// and one formatter, so the report right after a derive and a later reopen are
// the same bytes for the lineage part.
//
// The report names run IDs, definition and chain digests, keys, sizes, hashes
// and counts. It never prints inputs, grants, paths, step names or raw errors.
// A failed report write cannot undo a commit. Counts come only from committed
// records of the child. A dispatch alone does not prove a physical launch.

import fr "../flowrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"

LINEAGE_REPORT_BYTES :: 1 << 17

// Records the tally keeps. A longer journal reports counts as unavailable.
@(private)
Lineage_Tally :: struct {
	records:   [re.MAX_ATTEMPTS]re.Record,
	n:         int,
	seen:      [fr.MAX_BUDGET + 1]bool,
	per_step:  [fr.MAX_STEPS]u32,
	bad:       bool,
}

@(private)
lineage_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	t := (^Lineage_Tally)(ctx)
	if t == nil || record == nil {return}
	kind: re.Record_Kind
	key := record.event.key
	switch record.event.op {
	case .Reserve:
		kind = .Reserve
	case .Dispatch:
		kind = .Dispatch
		serial, step := key.ticket.serial, key.ticket.step
		if serial == 0 || serial > fr.MAX_BUDGET || step >= fr.MAX_STEPS {
			t.bad = true
			return
		}
		if !t.seen[serial] {
			t.seen[serial] = true
			t.per_step[step] += 1
		}
	case .Complete:
		if record.event.outcome != .Success || record.closed_count != 1 || record.closed[0].disposition != .Success {return}
		kind = .Accept
	case .Progress, .Stop, .Poll, .Recover:
		return
	case .Park, .Answer_True, .Answer_False, .Replace_Reserve, .Reconcile, .Loss, .Prompt_Reject, .Prompt_Retry, .Watch_Meta:
		// Question routes are not part of the reviewed rerun tally; report
		// counts as unavailable rather than guess.
		t.bad = true
		return
	}
	if t.n >= len(t.records) {
		t.bad = true
		return
	}
	t.records[t.n] = re.Record{kind = kind, serial = key.ticket.serial}
	t.n += 1
}

// Qualified counts of the child. Imports are the carried origins and add no
// dispatch. `known` is false when the committed journal could not be tallied.
Lineage_Counts :: struct {
	known:  bool,
	totals: re.Counts,
	steps:  [fr.MAX_STEPS]u32,
}

Lineage_Projection :: struct {
	l:              Lineage,
	child_revision: u64,
	child_chain:    [32]u8,
	terminal:       rs.Cause,
	parent_state:   Parent_State,
	counts:         Lineage_Counts,
}

Parent_State :: enum u8 {Unknown, Plain, Derived}

// Read the confirmed child, authenticate its manifest through the shared hook
// and tally its committed records. Read only. Any mismatch is a refusal.
lineage_project :: proc(root: string, id: u64, p: ^Lineage_Projection) -> st.Reason {
	p^ = {}
	tally := new(Lineage_Tally)
	if tally == nil {return .Limit}
	defer {
		tally^ = {}
		free(tally)
	}
	receipt, reason := session_read_observed(root, id, lineage_observe, tally)
	if reason != .None {return reason}
	header, _, fingerprint, decoded := decode_binding(receipt.binding[:])
	if !decoded || !binding_is_derived(receipt.binding[:]) || header.identity.run_id != id {return .Bad_Result}
	root_fd, device, _, walked := walk_root(root)
	if walked != .None {return walked}
	defer close_fd(root_fd)
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host, opened := open_named_dir(root_fd, string(name[:]))
	if opened != .None {return opened}
	defer close_fd(host)
	pinned: Pinned_Manifest
	defer derived_manifest_close(&pinned)
	if mr := derived_manifest_open(host, device, &receipt.binding, &pinned); mr != .None {return mr}
	value, checked := derived_binding_check(receipt.binding[:], derived_manifest_slice(&pinned), header.identity.definition, fingerprint)
	l, valid := lineage_decode(derived_manifest_slice(&pinned))
	if !checked || value.kind != .Derived || !valid || l.child != id || l.definition != header.identity.definition {return .Bad_Result}
	p.l, p.child_revision, p.child_chain, p.terminal = l, receipt.revision, receipt.chain, receipt.terminal.cause
	if parent, preason := session_read(root, l.parent); preason == .None {
		p.parent_state = .Derived if binding_is_derived(parent.binding[:]) else .Plain
	}
	imports := l.count
	if l.prefix.mode != .Invalid {
		if r := lineage_prefix_read(root_fd, host, device, &receipt, header, value, &l, &pinned); r != .None {
			p^ = {}
			return r
		}
		imports = u32(l.prefix.count)
	}
	p.counts = lineage_counts(tally, imports)
	return .None
}

@(private)
lineage_prefix_read :: proc(root, host: i32, device: u64, receipt: ^Receipt_Data,
	header: rs.Header, value: Binding_Check, l: ^Lineage, pinned: ^Pinned_Manifest,
) -> st.Reason {
	source, source_error := make([]u8, fr.MAX_INPUT_BYTES)
	if source_error != .None {return .Limit}
	defer delete(source)
	n, reason := read_private_file(host, "source", source, 0, device)
	if reason != .None {return reason}
	if n == 0 || sha256(source[:n]) != header.identity.definition {return .Bad_Result}
	plan, code := fr.plan_compile(source[:n], context.allocator)
	if code != .None || plan == nil {return .Bad_Result}
	defer fr.plan_release(&plan)
	seed, seed_error := new(Derived_Seed)
	if seed_error != .None {return .Limit}
	defer {
		derived_seed_release(seed)
		free(seed)
	}
	if r := derived_prefix_reconstruct(seed, root, device, receipt.binding[:], pinned.bytes[:], plan, header, value, l); r != .None {
		return r
	}
	if !derived_manifest_unchanged(host, device, pinned) {return .Stale}
	return .None
}

@(private)
lineage_counts :: proc(t: ^Lineage_Tally, imports: u32) -> (c: Lineage_Counts) {
	if t.bad || t.n + int(imports) > len(t.records) {return}
	for _ in 0 ..< imports {
		t.records[t.n] = re.Record{kind = .Import}
		t.n += 1
	}
	totals, ok := re.tally(t.records[:t.n])
	if !ok {return}
	c.known, c.totals, c.steps = true, totals, t.per_step
	return
}

@(private)
seed_kind_name :: proc "contextless" (k: rs.Seed_Kind) -> string {
	switch k {
	case .Ready: return "ready"
	case .Wave: return "wave"
	}
	return "ready"
}

@(private)
input_form_name :: proc "contextless" (f: Input_Form) -> string {
	switch f {
	case .Empty: return "empty"
	case .Single: return "single"
	case .Joined: return "joined"
	}
	return "empty"
}

@(private)
bput_field_u64 :: proc(b: ^Builder, name: string, v: u64, comma := true) {
	if comma {bput(b, ",")}
	bput(b, "\"")
	bput(b, name)
	bput(b, "\":\"")
	bput_u64(b, v)
	bput(b, "\"")
}

@(private)
bput_field_hex :: proc(b: ^Builder, name: string, d: [32]u8) {
	bput(b, ",\"")
	bput(b, name)
	bput(b, "\":\"")
	bput_hex32(b, d)
	bput(b, "\"")
}

@(private)
bput_counts :: proc(b: ^Builder, c: ^Lineage_Counts) {
	bput(b, ",\"counts\":")
	if !c.known {
		bput(b, "null")
		return
	}
	bput(b, "{")
	bput_field_u64(b, "reservations", u64(c.totals.reservations), false)
	bput_field_u64(b, "executed", u64(c.totals.executed))
	bput_field_u64(b, "accepted", u64(c.totals.accepted))
	bput_field_u64(b, "imports", u64(c.totals.imports))
	bput(b, ",\"steps\":[")
	first := true
	for n, step in c.steps {
		if n == 0 {continue}
		if !first {bput(b, ",")}
		first = false
		bput(b, "{\"step\":\"")
		bput_u64(b, u64(step))
		bput(b, "\",\"executed\":\"")
		bput_u64(b, u64(n))
		bput(b, "\"}")
	}
	bput(b, "]}")
}

// The lineage object, shared by the rerun report and the reopen command.
@(private)
bput_lineage :: proc(b: ^Builder, p: ^Lineage_Projection) {
	l := &p.l
	bput(b, "{")
	bput_field_u64(b, "parent", l.parent, false)
	bput_field_u64(b, "child", l.child)
	bput_field_u64(b, "head_revision", l.revision)
	bput_field_hex(b, "chain", l.chain)
	bput_field_hex(b, "parent_definition", l.parent_definition)
	bput_field_hex(b, "definition", l.definition)
	bput(b, ",\"parent_binding\":\"")
	switch p.parent_state {
	case .Unknown: bput(b, "unknown")
	case .Plain: bput(b, "plain")
	case .Derived: bput(b, "derived")
	}
	bput(b, "\",\"kind\":\"")
	bput(b, seed_kind_name(l.kind))
	bput(b, "\",\"form\":\"")
	bput(b, input_form_name(l.form))
	bput(b, "\"")
	bput_field_u64(b, "step", u64(l.step))
	bput_field_u64(b, "base_used", u64(l.base_used))
	bput(b, ",\"deliveries\":[")
	for i in 0 ..< int(l.count) {
		if i > 0 {bput(b, ",")}
		o := l.origins[i]
		bput(b, "{\"slot\":\"")
		bput_u64(b, u64(i))
		bput(b, "\",\"origin_run\":\"")
		bput_u64(b, o.key.identity.run_id)
		bput(b, "\",\"origin\":")
		bput_key(b, o.key)
		bput(b, ",\"ref\":")
		bput_ref_or_null(b, o.ref)
		bput(b, ",\"destination\":[\"")
		bput_u64(b, l.child)
		bput(b, "\",\"")
		bput_u64(b, u64(l.step))
		bput(b, "\",\"")
		bput_u64(b, u64(i))
		bput(b, "\"]}")
	}
	bput(b, "]")
	if l.prefix.mode != .Invalid {bput_prefix_history(b, &l.prefix)}
	bput_counts(b, &p.counts)
	bput(b, "}")
}

@(private)
bput_prefix_history :: proc(b: ^Builder, p: ^Prefix_Lineage) {
	bput(b, ",\"mode\":\"")
	bput(b, "preserve" if p.mode == .Preserve else "fresh")
	bput(b, "\"")
	if p.family_parent == 0 {bput(b, ",\"family_parent\":null")} else {bput_field_u64(b, "family_parent", p.family_parent)}
	bput_field_u64(b, "family_root", p.family_root)
	bput_field_u64(b, "recovery_root", p.recovery_root)
	bput_field_hex(b, "ancestor_commitment", p.ancestors)
	bput_field_hex(b, "projection_digest", p.overlay)
	bput(b, ",\"history\":[")
	for row, i in p.rows[:p.count] {
		if i > 0 {bput(b, ",")}
		bput(b, "{")
		bput_field_u64(b, "origin_run", row.key.identity.run_id, false)
		bput(b, ",\"origin\":")
		bput_key(b, row.key)
		bput(b, ",\"ref\":")
		bput_ref_or_null(b, row.output)
		bput_field_u64(b, "issue_revision", row.issue_revision)
		bput_field_u64(b, "dispatch_revision", row.dispatch_revision)
		bput_field_u64(b, "close_revision", row.close_revision)
		bput_field_u64(b, "origin_head_revision", row.head_revision)
		bput_field_hex(b, "origin_head_chain", row.head_chain)
		bput_field_hex(b, "publisher_receipt", row.publisher)
		bput_field_u64(b, "receiving_step", u64(row.receiving_step))
		bput(b, "}")
	}
	bput(b, "]")
}

// `noko session lineage ID --store ROOT [--output json]`. Usage is 2. An
// unavailable or unconfirmed child is 1 with nothing on stdout.
session_lineage_main :: proc(args: []string) -> int {
	if len(args) == 2 && args[1] == "--help" {
		return 0 if fr.native_write(.Out, HELP_LINEAGE) else 1
	}
	id, root, ok := parse_lineage(args)
	if !ok {
		_ = fr.native_write(.Err, "noko session: error: usage\n")
		return 2
	}
	p := new(Lineage_Projection)
	if p == nil {
		_ = fr.native_write(.Err, "noko session: error: out of memory\n")
		return 1
	}
	defer {
		p^ = {}
		free(p)
	}
	if reason := lineage_project(root, id, p); reason != .None {
		_ = fr.native_write(.Err, "noko session: error: confirmed lineage unavailable\n")
		return 1
	}
	storage: [LINEAGE_REPORT_BYTES]u8
	b := Builder{buf = storage[:], ok = true}
	bput(&b, "{\"lineage\":")
	bput_lineage(&b, p)
	bput(&b, ",\"head\":{\"revision\":\"")
	bput_u64(&b, p.child_revision)
	bput(&b, "\",\"digest\":\"")
	bput_hex32(&b, p.child_chain)
	bput(&b, "\",\"cause\":\"")
	bput(&b, cause_name(p.terminal))
	bput(&b, "\"}}\n")
	if !b.ok || !fr.native_write(.Out, string(storage[:b.n])) {
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	}
	return 0
}

// Render the report of a published child. The lineage part is read back from
// the committed child. If that read fails the lineage is null and the child
// outcome still reports what the run produced.
@(private)
render_rerun :: proc(b: ^Builder, root: string, result: ^Derive_Outcome, out: ^Report, p: ^Lineage_Projection) {
	have := lineage_project(root, result.child, p) == .None
	bput(b, "{\"rerun\":{")
	bput(b, "\"parent\":\"")
	bput_u64(b, result.parent)
	bput(b, "\",\"child\":\"")
	bput_u64(b, result.child)
	bput(b, "\",\"selection\":{\"step\":\"")
	bput_u64(b, u64(result.target.step))
	bput(b, "\",\"wave\":\"")
	bput_u64(b, u64(result.target.wave))
	bput(b, "\",\"item\":\"")
	bput_u64(b, u64(result.target.item))
	bput(b, "\",\"kind\":\"")
	bput(b, seed_kind_name(result.kind))
	bput(b, "\",\"form\":\"")
	bput(b, input_form_name(result.form))
	bput(b, "\"},\"lineage\":")
	if have {bput_lineage(b, p)} else {bput(b, "null")}
	bput(b, ",\"outcome\":")
	switch {
	case out.kind == .View_Report && out.view.has_terminal:
		bput_terminal(b, out.view.terminal, false)
	case out.kind == .Error:
		bput(b, "{\"error\":\"")
		bput(b, report_code(out))
		bput(b, "\"}")
	case:
		bput(b, "null")
	}
	bput(b, "}}\n")
}

// Detail only for an unpublished blocked refusal whose disclosure was checked.
@(private)
rerun_blocked_report :: proc(out: ^Report, result: ^Derive_Outcome, buf: []u8) -> (string, bool) {
	if result.published || result.select.reason != .Blocked || out.has_unknown || report_code(out) != "rerun_blocked" {
		return "", false
	}
	return blocked_line(result.disclosure, buf)
}

// `noko workflow rerun ...`. Pure parsing runs first. A refusal before the
// child names exist leaves the store unchanged. After publication the report
// is printed whatever the child outcome was, and the exit code is the
// ordinary run exit code.
rerun_main :: proc(tail: []string) -> int {
	fr.native_ignore_sigpipe()
	platform := native_platform()
	args, kind := parse_rerun(tail)
	switch kind {
	case .Help:
		return 0 if platform.write(nil, .Out, HELP_RERUN) else 1
	case .Usage:
		out := Report{kind = .Error, verb = "rerun"}
		report_error(&out, "usage")
		_ = write_error_line(&out, platform)
		return 2
	case .Ok:
	}
	req := Derive_Request{root = args.root, parent = args.parent, child = args.child, step_id = args.step_id, has_grant = args.has_grant, grant = args.grant}
	out: Report
	result := new(Derive_Outcome)
	if result == nil {
		out = Report{kind = .Error, verb = "rerun"}
		report_error(&out, "out_of_memory")
		_ = write_error_line(&out, platform)
		return 1
	}
	defer {
		result^ = {}
		free(result)
	}
	code := rerun_derive(req, platform, context.allocator, &out, result)
	out.verb = "rerun"
	if !result.published {
		// One write of either the checked blocker line or the ordinary line.
		buf: [BLOCKED_LINE_BYTES]u8
		if line, detailed := rerun_blocked_report(&out, result, buf[:]); detailed {
			_ = platform.write(platform.ctx, .Err, line)
		} else {
			_ = write_error_line(&out, platform)
		}
		return code
	}
	p := new(Lineage_Projection)
	storage := new([LINEAGE_REPORT_BYTES]u8)
	defer {
		if p != nil {
			p^ = {}
			free(p)
		}
		if storage != nil {free(storage)}
	}
	if p == nil || storage == nil {
		err := out
		report_error(&err, "out_of_memory")
		_ = write_error_line(&err, platform)
		return 1
	}
	b := Builder{buf = storage[:], ok = true}
	render_rerun(&b, args.root, result, &out, p)
	if !b.ok || !platform.write(platform.ctx, .Out, string(storage[:b.n])) {
		err := out
		report_error(&err, "write_failed")
		_ = write_error_line(&err, platform)
		return 1
	}
	return code
}
