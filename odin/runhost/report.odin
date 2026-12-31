package runhost

import "../agentaccess"

// Compact LF-terminated JSON views on stdout (design.md "Command boundary").
// Fixed field order; unsigned values as decimal strings; hashes lowercase
// hex; enum names lowercase snake case. No payloads, paths or secrets.

import rs "../runstate"
import st "../runstore"
import "core:mem"

@(private)
cause_name :: proc "contextless" (c: rs.Cause) -> string {
	switch c {
	case .None: return "none"
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Step_Limit: return "step_limit"
	case .Timeout: return "timeout"
	case .Cancelled: return "cancelled"
	case .Stalled: return "stalled"
	case .Ambiguous: return "ambiguous"
	case .Exhausted: return "exhausted"
	case .Internal: return "internal"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "none"
}

@(private)
disposition_name :: proc "contextless" (d: rs.Disposition) -> string {
	switch d {
	case .Absent: return "absent"
	case .Success: return "success"
	case .Failure: return "failure"
	case .Unlaunched: return "unlaunched"
	case .Uncertain: return "uncertain"
	}
	return "absent"
}

@(private)
phase_name :: proc "contextless" (p: rs.Active_Phase) -> string {
	switch p {
	case .Reserved: return "reserved"
	case .Dispatched: return "dispatched"
	case .Rejected: return "rejected"
	}
	return "reserved"
}

@(private)
resolution_name :: proc "contextless" (r: st.Resolution) -> string {
	switch r {
	case .Unresolved: return "unresolved"
	case .Not_Selected: return "not_selected"
	case .Selected: return "selected"
	case .Conflict: return "conflict"
	}
	return "unresolved"
}

@(private)
Builder :: struct {
	buf: []u8,
	n:   int,
	ok:  bool,
}

@(private)
bput :: proc(b: ^Builder, s: string) {
	if !b.ok {
		return
	}
	if b.n + len(s) > len(b.buf) {
		b.ok = false
		return
	}
	copy(b.buf[b.n:], s)
	b.n += len(s)
}

@(private)
bput_u64 :: proc(b: ^Builder, v: u64) {
	tmp: [20]u8
	i := len(tmp)
	x := v
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	bput(b, string(tmp[i:]))
}

@(private)
bput_qstr :: proc(b: ^Builder, s: string) {
	bput(b, "\"")
	bput(b, s)
	bput(b, "\"")
}

@(private)
bput_hex32 :: proc(b: ^Builder, digest: [32]u8) {
	tmp: [64]u8
	d := digest
	n := hex_lower(tmp[:], d[:])
	bput(b, string(tmp[:n]))
}

// The exact AUTHORITY/ID/SEQ token of a verified snapshot. Bad bytes print
// nothing, so a damaged token never reaches the output.
@(private)
bput_snapshot :: proc(b: ^Builder, snap: []u8) {
	c, ok := catalog_snapshot_decode(snap)
	if !ok {
		return
	}
	tmp: [32]u8
	n := hex_lower(tmp[:], snap[:16])
	bput(b, string(tmp[:n]))
	bput(b, "/")
	bput(b, c.id)
	bput(b, "/")
	bput_u64(b, u64(c.sequence))
}

@(private)
bput_key :: proc(b: ^Builder, key: rs.Key) {
	// [serial, step, wave, item, attempt] as decimal strings.
	bput(b, "[\"")
	bput_u64(b, u64(key.ticket.serial))
	bput(b, "\",\"")
	bput_u64(b, u64(key.ticket.step))
	bput(b, "\",\"")
	bput_u64(b, u64(key.ticket.wave))
	bput(b, "\",\"")
	bput_u64(b, u64(key.ticket.item))
	bput(b, "\",\"")
	bput_u64(b, key.attempt)
	bput(b, "\"]")
}

@(private)
bput_key_or_null :: proc(b: ^Builder, key: rs.Key) {
	if key.ticket.serial == 0 && key.attempt == 0 {
		bput(b, "null")
		return
	}
	bput_key(b, key)
}

@(private)
bput_ref_or_null :: proc(b: ^Builder, ref: rs.Ref) {
	if ref.size == 0 {
		bput(b, "null")
		return
	}
	bput(b, "{\"size\":\"")
	bput_u64(b, u64(ref.size))
	bput(b, "\",\"hash\":\"")
	bput_hex32(b, ref.hash)
	bput(b, "\"}")
}

@(private)
bput_terminal :: proc(b: ^Builder, t: rs.Terminal, structural: bool) {
	bput(b, "{")
	if structural {
		bput(b, "\"id\":\"")
		bput_u64(b, t.identity.run_id)
		bput(b, "\",\"definition\":\"")
		bput_hex32(b, t.identity.definition)
		bput(b, "\",\"policy\":\"")
		bput_hex32(b, t.identity.policy)
		bput(b, "\",\"revision\":\"")
		bput_u64(b, t.revision)
		bput(b, "\",\"used\":\"")
		bput_u64(b, u64(t.used))
		bput(b, "\",\"highest_attempt\":\"")
		bput_u64(b, t.highest_attempt)
		bput(b, "\",")
	}
	bput(b, "\"cause\":\"")
	bput(b, cause_name(t.cause))
	bput(b, "\",\"decisive\":")
	bput_key_or_null(b, t.decisive)
	bput(b, ",\"sink\":")
	bput_ref_or_null(b, t.sink)
	bput(b, ",\"uncertain\":[")
	for i in 0 ..< int(t.uncertain_count) {
		if i > 0 {
			bput(b, ",")
		}
		if i < len(t.uncertain) {
			bput_key(b, t.uncertain[i])
		}
	}
	bput(b, "]}")
}

@(private)
render_view_json :: proc(b: ^Builder, v: View) {
	bput(b, "{\"id\":\"")
	bput_u64(b, v.identity.run_id)
	bput(b, "\",\"definition\":\"")
	bput_hex32(b, v.identity.definition)
	bput(b, "\",\"policy\":\"")
	bput_hex32(b, v.identity.policy)
	bput(b, "\",\"revision\":\"")
	bput_u64(b, v.revision)
	bput(b, "\",\"digest\":\"")
	bput_hex32(b, v.digest)
	if v.has_plan {
		bput(b, "\",\"planRevision\":\"")
		bput_hex32(b, v.plan_revision)
		bput(b, "\",\"planInstance\":\"")
		bput_hex32(b, v.plan_instance)
		if v.has_snapshot {
			bput(b, "\",\"snapshot\":\"")
			snap := v.snapshot // a parameter is not addressable
			bput_snapshot(b, snap[:v.snapshot_n])
		}
	}
	bput(b, "\",\"used\":\"")
	bput_u64(b, u64(v.used))
	bput(b, "\",\"highest_attempt\":\"")
	bput_u64(b, v.highest_attempt)
	bput(b, "\",\"active\":[")
	for i in 0 ..< v.active_count {
		if i > 0 {
			bput(b, ",")
		}
		a := v.active[i]
		bput(b, "{\"key\":")
		bput_key(b, a.key)
		bput(b, ",\"phase\":\"")
		bput(b, phase_name(a.phase))
		bput(b, "\",\"reservation_revision\":\"")
		bput_u64(b, a.reservation_revision)
		bput(b, "\",\"dispatch_revision\":\"")
		bput_u64(b, a.dispatch_revision)
		bput(b, "\",\"last_progress_ms\":\"")
		bput_u64(b, a.last_progress_ms)
		bput(b, "\"}")
	}
	bput(b, "],\"receipts\":[")
	for i in 0 ..< v.receipt_count {
		if i > 0 {
			bput(b, ",")
		}
		r := v.receipts[i]
		bput(b, "{\"key\":")
		// Receipt rows carry ticket plus its final attempt as the key.
		bput_key(b, rs.Key{identity = v.identity, ticket = r.ticket, attempt = r.attempt})
		bput(b, ",\"revision\":\"")
		bput_u64(b, r.revision)
		bput(b, "\",\"disposition\":\"")
		bput(b, disposition_name(r.disposition))
		bput(b, "\",\"failure\":\"")
		bput(b, cause_name(r.failure))
		bput(b, "\",\"output\":")
		if r.disposition == .Success {
			bput_ref_or_null(b, r.output)
		} else {
			bput(b, "null")
		}
		bput(b, "}")
	}
	bput(b, "],\"terminal\":")
	if v.has_terminal {
		bput_terminal(b, v.terminal, false)
	} else {
		bput(b, "null")
	}
	if v.has_pending {
		render_pending(b, v)
	}
	if v.v2 {
		render_v2_fields(b, v)
	}
	if v.agent_access_n > 0 {
		bput(b, ",\"agentAccess\":")
		access := v.agent_access // a parameter is not addressable
		bput(b, string(access[:v.agent_access_n]))
	}
	// Commands keep their own member; every other kind shares "stepFailures".
	render_failures(b, v, ",\"commandFailures\":[", true)
	render_failures(b, v, ",\"stepFailures\":[", false)
	if v.calls_n > 0 {
		bput(b, ",\"calls\":")
		calls := v.calls // a parameter is not addressable
		bput(b, string(calls[:v.calls_n]))
	}
	if v.watch_on {
		bput(b, ",\"watch\":{\"nudges\":\"")
		bput_u64(b, u64(v.watch_nudges))
		bput(b, "\",\"restarts\":\"")
		bput_u64(b, u64(v.watch_restarts))
		bput(b, "\",\"usage\":{\"launched\":\"")
		bput_u64(b, u64(v.watch_usage.launched))
		bput(b, "\",\"pending\":\"")
		bput_u64(b, u64(v.watch_usage.pending))
		bput(b, "\",\"reported\":\"")
		bput_u64(b, u64(v.watch_usage.reported))
		bput(b, "\",\"unreported\":\"")
		bput_u64(b, u64(v.watch_usage.unreported))
		bput(b, "\",\"zero\":\"")
		bput_u64(b, u64(v.watch_usage.zero))
		bput(b, "\",\"unitsNano\":\"")
		bput_u64(b, v.watch_usage.units_nano)
		bput(b, "\",\"complete\":")
		bput(b, "true" if v.watch_usage.complete else "false")
		bput(b, "}}")
	}
	bput(b, "}\n")
}

@(private)
render_failures :: proc(b: ^Builder, v: View, member: string, commands: bool) {
	count := 0
	for i in 0 ..< v.failure_count {
		row := v.failures[i] // a parameter is not addressable
		if (row.kind == .Command && !row.fanout) != commands {continue}
		bput(b, member if count == 0 else ",")
		count += 1
		bput(b, "{\"key\":")
		bput_key(b, row.key)
		bput(b, ",\"result\":")
		bput(b, string(row.text[:row.n]))
		bput(b, "}")
	}
	if count > 0 {bput(b, "]")}
}

// Version two only, appended after the version one fields. The head revision
// and digest are the view's own "revision" and "digest". Each pending row has
// everything a reconcile command needs besides the operator's decision.
@(private)
render_v2_fields :: proc(b: ^Builder, v: View) {
	bput(b, ",\"contract\":\"2\",\"state\":\"")
	switch {
	case v.has_terminal: bput(b, "terminal")
	case v.paused: bput(b, "paused_uncertain")
	case: bput(b, "running")
	}
	bput(b, "\",\"pending\":[")
	for i in 0 ..< v.pending_count {
		if i > 0 {
			bput(b, ",")
		}
		p := v.pending[i]
		bput(b, "{\"key\":")
		bput_key(b, p.item.key)
		bput(b, ",\"operation\":\"")
		bput_hex32(b, p.item.id)
		bput(b, "\",\"dispatch_revision\":\"")
		bput_u64(b, p.item.dispatch_revision)
		bput(b, "\",\"dispatch_digest\":\"")
		bput_hex32(b, p.digest)
		bput(b, "\"}")
	}
	bput(b, "]")
}

@(private)
render_structural_json :: proc(b: ^Builder, s: st.Summary) {
	bput(b, "{\"id\":\"")
	bput_u64(b, s.identity.run_id)
	bput(b, "\",\"revision\":\"")
	bput_u64(b, s.revision)
	bput(b, "\",\"digest\":\"")
	bput_hex32(b, s.digest)
	bput(b, "\",\"terminal\":")
	if s.terminal.cause == .None {
		// Non-terminal structural fallback: there is no terminal
		// object to describe. Emit null, never a zeroed shell.
		bput(b, "null")
	} else {
		bput_terminal(b, s.terminal, true)
	}
	bput(b, ",\"verification\":\"structural\"}\n")
}

@(private)
exit_for_report :: proc(out: ^Report) -> int {
	code := exit_for_outcome(out)
	// A failed release never replaces the exit of a failure, stop or timeout.
	return 1 if code == 0 && out.cleanup_failed else code
}

@(private = "file")
exit_for_outcome :: proc(out: ^Report) -> int {
	switch out.kind {
	case .Error:
		if report_code(out) == "usage" {
			return 2
		}
		return 1
	case .Pending_Cancel:
		return 1
	case .Structural_Report:
		return 1
	case .Model_Report:
		return 0
	case .View_Report:
		if out.op == .Status || (out.view.has_pending && out.op != .Cancel) {
			return 0
		}
		cause := rs.Cause.None
		if out.view.has_terminal {
			cause = out.view.terminal.cause
		}
		if out.op == .Cancel {
			return 0 if cause == .Cancelled else 1
		}
		// Only a committed operator decision exits 0. The workflow itself
		// failed. A stop that won the sample keeps its own exit code.
		if out.op == .Reconcile && out.reconciled && cause == .Failed {
			return 0
		}
		#partial switch cause {
		case .Succeeded: return 0
		case .Cancelled: return 130
		case .Timeout: return 124
		case:
			return 1
		}
	case .None:
		return 1
	}
	return 1
}

@(private)
write_error_line :: proc(out: ^Report, platform: Platform) -> bool {
	// `noko: workflow VERB: CODE` plus LF; unknown commits append the exact
	// predecessor and proposed coordinates on the same line.
	b: Builder
	buf: [512]u8
	b.buf = buf[:]
	b.ok = true
	bput(&b, "noko: workflow ")
	bput(&b, out.verb)
	bput(&b, ": ")
	bput(&b, report_code(out))
	if out.access.set {
		bput(&b, " node=")
		bput(&b, string(out.access.node[:out.access.node_len]))
		bput(&b, " route=")
		bput(&b, out.access.route)
		bput(&b, " agentSandbox=")
		bput(&b, agentaccess.name(out.access.level))
	}
	if out.command.set {
		bput(&b, " node=")
		bput(&b, string(out.command.node[:out.command.node_len]))
		bput(&b, " name=")
		bput(&b, string(out.command.name[:out.command.name_len]))
	}
	if out.container.set {
		// An engine endpoint is refused before any node is looked at.
		if out.container.node_len > 0 {
			bput(&b, " node=")
			bput(&b, string(out.container.node[:out.container.node_len]))
		}
		bput(&b, " reason=")
		bput(&b, out.container.reason)
	}
	if out.call.set {
		bput(&b, " workflow=")
		bput(&b, string(out.call.id[:out.call.id_len]))
	}
	if out.has_unknown {
		bput(&b, " id=")
		bput_u64(&b, out.unknown_id)
		bput(&b, " previous=")
		if out.unknown_has_prev {
			bput_u64(&b, out.unknown_prev_rev)
			bput(&b, ":")
			bput_hex32(&b, out.unknown_prev_digest)
		} else {
			bput(&b, "none")
		}
		bput(&b, " proposed=")
		bput_u64(&b, out.unknown_prop_rev)
		bput(&b, ":")
		bput_hex32(&b, out.unknown_prop_digest)
		if out.has_resolution {
			bput(&b, " resolution=")
			bput(&b, resolution_name(out.unknown_resolution))
		}
	}
	bput(&b, "\n")
	if !b.ok {
		return false
	}
	return platform.write(platform.ctx, .Err, string(b.buf[:b.n]))
}

// `noko: workflow VERB: cleanup_failed`, the separate report of a release that
// did not succeed beside a result that stands.
@(private)
write_cleanup_line :: proc(out: ^Report, platform: Platform) {
	line := out^
	line.kind = .Error
	line.has_unknown, line.access.set, line.command.set, line.container.set, line.call.set = false, false, false, false, false
	report_error(&line, "cleanup_failed")
	_ = write_error_line(&line, platform)
}

// Render a report and return the process exit code. Reporting never reruns
// work and never mutates the journal.
@(private)
render_report :: proc(out: ^Report, platform: Platform, a: mem.Allocator) -> int {
	code := exit_for_report(out)
	// Stderr only, after the output: the view bytes are the same either way.
	defer if out.cleanup_failed && out.kind != .Error {write_cleanup_line(out, platform)}
	switch out.kind {
	case .Error:
		_ = write_error_line(out, platform)
		return code
	case .Pending_Cancel:
		if !platform.write(platform.ctx, .Out, "{\"cancel\":\"requested\"}\n") {
			err := out^
			report_error(&err, "write_failed")
			_ = write_error_line(&err, platform)
			return 1
		}
		return code
	case .Model_Report:
		ok := platform.write(platform.ctx, .Out, string(out.model_json[:out.model_len]))
		mem.zero_explicit(raw_data(out.model_json), len(out.model_json))
		delete(out.model_json, a)
		out.model_json = nil
		if !ok {
			err := out^
			err.kind = .Error
			report_error(&err, "write_failed")
			_ = write_error_line(&err, platform)
			return 1
		}
		return code
	case .Structural_Report, .View_Report:
		buf, err := make([]u8, 1 << 17, a)
		if err != nil {
			_ = write_error_line(out, platform)
			return 1
		}
		defer delete(buf, a)
		b := Builder{buf = buf, ok = true}
		if out.kind == .View_Report {
			render_view_json(&b, out.view)
		} else {
			render_structural_json(&b, out.summary)
		}
		if !b.ok || !platform.write(platform.ctx, .Out, string(buf[:b.n])) {
			err2 := out^
			err2.kind = .Error
			report_error(&err2, "write_failed")
			_ = write_error_line(&err2, platform)
			return 1
		}
		if out.kind == .Structural_Report {
			_ = write_error_line(out, platform)
		}
		return code
	case .None:
		return 1
	}
	return 1
}
