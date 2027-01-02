package cli

// Effectful composition for `workflow validate` and `workflow run`
// (planhost design.md "Composition and lifetime" 4-5). Every effect goes
// through Host so tests inject snapshot, signal, driver and write
// failures. Order for run: argv shape -> read once -> planhost.open
// (compile+admit exactly once) -> wipe input -> driver -> arm ->
// local.execute once -> disarm -> release -> report. Until admission
// succeeds there is no arm, grant use, worker start or output.

import "core:mem"
import "core:strings"
import "../../agentaccess"
import fp "../../flowplan"
import local "../../flowplan/local"
import ph ".."
import fr "../../flowrun"
import "../../flowusage"

Host :: struct {
	ctx:             rawptr,
	snapshot_plain:  proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot,
	snapshot_strict: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot,
	write:           proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool,
	arm:             proc(ctx: rawptr) -> bool,
	disarm:          proc(ctx: rawptr),
	// Build the complete driver for one admitted run. Called only after
	// successful admission, before arming; never launches anything.
	driver:          proc(ctx: rawptr, grant: ^fr.Grant) -> local.Driver,
	// Filesystem admission of a standalone grant before the driver exists.
	// Never launches. Nil denies every standalone grant.
	check_grant:     proc(ctx: rawptr, grant: ^fr.Grant) -> bool,
}

// Every agent step of the effective plan, including untaken branches, must use
// the one node the operator bound. False means no standalone dispatch.
@(private)
standalone_plan_ok :: proc(plan: ^fp.Plan, g: ^fr.Grant) -> bool {
	s, ok := fp.summary(plan)
	if !ok || s.steps > ph.MAX_STEPS { return false }
	ids: [ph.MAX_STEPS]string
	n := 0
	for i in 0 ..< s.steps {
		st, found := fp.step(plan, fp.Step_Index(i))
		if !found { return false }
		nv, nfound := fp.node(plan, st.node)
		if !nfound { return false }
		if nv.kind == .Agent {
			ids[n] = nv.id
			n += 1
		}
	}
	return fr.standalone_admit(g, ids[:n])
}

@(private)
write_all :: proc(h: Host, stream: fr.Stream, data: string) -> bool {
	return h.write(h.ctx, stream, data)
}

@(private)
run_line :: proc(h: Host, text: string) -> int {
	buf: [512]u8
	n := copy(buf[:], "noko: workflow run: ")
	n += copy(buf[n:], text)
	buf[n] = '\n'
	_ = write_all(h, .Err, string(buf[:n + 1]))
	return 1
}

@(private)
report_run_code :: proc(h: Host, c: fr.Code) -> int {
	if c == .Usage {
		_ = run_line(h, "usage")
		return 2
	}
	_ = run_line(h, fr.code_text(c))
	return fr.exit_code(c)
}

@(private)
access_line :: proc(h: Host, r: fr.Access_Refusal) -> int {
	buf: [480]u8
	text := fr.access_refusal_text(buf[:], r)
	if text == "" { return report_run_code(h, .Access_Unsupported) }
	_ = run_line(h, text)
	return fr.exit_code(.Access_Unsupported)
}

// `noko: workflow: <text>\n` on stderr with the given exit status;
// staging makes a short buffer fail closed to the internal line.
@(private)
workflow_line :: proc(h: Host, text: string, code: int) -> int {
	buf: [8256]u8
	n := copy(buf[:], "noko: workflow: ")
	if n + len(text) + 1 > len(buf) {
		n = copy(buf[:], "noko: workflow: internal")
	} else {
		n += copy(buf[n:], text)
	}
	buf[n] = '\n'
	_ = write_all(h, .Err, string(buf[:n + 1]))
	return code
}

@(private)
strict_line :: proc(h: Host, d: fp.Diagnostic) -> int {
	if c, is_static := ph.static_code(d); is_static {
		return workflow_line(h, "out_of_memory" if c == .Out_Of_Memory else "internal", 1)
	}
	buf: [8192]u8
	n, ok := ph.describe(d, buf[:])
	if !ok { return workflow_line(h, "internal", 1) }
	return workflow_line(h, string(buf[:n]), 1)
}

@(private)
wipe_snapshot :: proc(snap: fr.Snapshot, a: mem.Allocator) {
	if snap.backing != nil {
		mem.zero_explicit(raw_data(snap.backing), len(snap.backing))
		delete(snap.backing, a)
	}
}

// Snapshot failure line for run. Strict excess bytes synthesize the
// compiler's Syntax Limit; other strict failures use the workflow
// prefix. Plain run keeps the run prefix and flowrun exits.
@(private)
snap_fail_run :: proc(h: Host, st: fr.Snapshot_Status, strict: bool) -> int {
	switch st {
	case .Io:
		return report_run_code(h, .Io)
	case .Out_Of_Memory:
		if strict { return workflow_line(h, "out_of_memory", 1) }
		return report_run_code(h, .Out_Of_Memory)
	case .Limit:
		if strict { return strict_line(h, ph.limit_diagnostic()) }
		return report_run_code(h, .Limit)
	case .Ok:
	}
	return 0
}

@(private)
diag_fail_run :: proc(h: Host, d: fp.Diagnostic, strict: bool) -> int {
	if d.phase == .Execution && d.code == .Usage {
		return report_run_code(h, .Usage)
	}
	if strict { return strict_line(h, d) }
	return report_run_code(h, compact_fr_code(d))
}

// `tail` is argv after `workflow run`. Closed to the checked window form.
execute_run :: proc(h: Host, full_tail: []string, a: mem.Allocator) -> int {
	return run_body(h, full_tail, a, false)
}

// Additive explicit opt in for the standalone run path. Same pipeline as
// execute_run with the checked window compile and the window execute entry.
execute_run_windows :: proc(h: Host, full_tail: []string, a: mem.Allocator, completed: ^bool = nil) -> int {
	return run_body(h, full_tail, a, true, completed)
}

@(private)
run_body :: proc(h: Host, full_tail: []string, a: mem.Allocator, windows: bool, completed: ^bool = nil) -> int {
	usage_args: [MAX_STANDALONE_USAGE_TAIL]string
	tail, want_usage, usage_ok := strip_usage(full_tail, usage_args[:])
	if !usage_ok { return report_run_code(h, .Usage) }
	strict := len(tail) >= 1 && tail[0] == "--file"
	owned: [14]string
	args: []string
	if strict {
		normalized, ok := normalize_strict_run(tail, owned[:])
		if !ok { return report_run_code(h, .Usage) }
		args = normalized
	} else {
		if len(tail) > 1 {
			for t in tail[1:] {
				if t == "--file" { return report_run_code(h, .Usage) }
			}
		}
		args = tail
	}

	// Only the positional form may select a standalone provider route. The
	// strict --file form keeps the Claude-only parser.
	req: fr.Request
	code: fr.Code
	if strict {
		req, code = fr.decide(args)
	} else {
		req, code = fr.decide_standalone(args)
	}
	if code != .None { return report_run_code(h, code) }
	if req.help {
		if !write_all(h, .Out, fr.HELP_TEXT) { return report_run_code(h, .Write_Failed) }
		return 0
	}
	if len(req.path) > fr.MAX_PATH_BYTES { return report_run_code(h, .Io) }

	// Opt-in usage storage is allocated before any read or launch.
	collector: ^fr.Usage_Collector
	if want_usage {
		c, err := new(fr.Usage_Collector, a)
		if err != nil { return report_run_code(h, .Out_Of_Memory) }
		collector = c
	}
	defer if collector != nil {
		mem.zero_explicit(collector, size_of(fr.Usage_Collector))
		free(collector, a)
	}

	snap_fn := h.snapshot_strict if strict else h.snapshot_plain
	snap := snap_fn(h.ctx, req.path, a)
	if snap.status != .Ok { return snap_fail_run(h, snap.status, strict) }

	caps := ph.local_caps(req.has_grant)
	plan, diag := open_for(snap.bytes, caps, a, windows)
	wipe_snapshot(snap, a)
	if diag.code != .None { return diag_fail_run(h, diag, strict) }
	defer fp.release(&plan)

	gp: ^fr.Grant
	if req.has_grant { gp = &req.grant }
	if req.has_grant && req.grant.standalone.active {
		// Binding and filesystem admission precede the driver, the signals
		// and every worker. Static diagnostics only.
		if !standalone_plan_ok(&plan, gp) { return report_run_code(h, .Denied) }
		if h.check_grant == nil || !h.check_grant(h.ctx, gp) { return report_run_code(h, .Denied) }
	}
	cfg := fr.Run_Config{run_id = 1, max_steps = req.max_steps, deadline_ms = req.deadline_ms, grant = gp, usage = collector}
	return admitted_body(h, &plan, caps, cfg, strict, a, windows, completed)
}

// The one place that picks the compile mode. A grant never selects it.
@(private)
open_for :: proc(source: []u8, caps: fp.Capabilities, a: mem.Allocator, windows: bool) -> (fp.Plan, fp.Diagnostic) {
	if windows { return ph.open_checked(source, nil, caps, a) }
	return ph.open(source, nil, caps, a)
}

// The caller retains ownership of plan and keeps it alive through execution.
// Closed to tagged window plans, which local.execute refuses.
execute_admitted :: proc(h: Host, plan: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, strict: bool, a: mem.Allocator, completed: ^bool = nil) -> int {
	return admitted_body(h, plan, caps, cfg, strict, a, false, completed)
}

// Additive entry for a plan opened with planhost.open_checked.
execute_admitted_windows :: proc(h: Host, plan: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, strict: bool, a: mem.Allocator) -> int {
	return admitted_body(h, plan, caps, cfg, strict, a, true)
}

@(private)
admitted_body :: proc(h: Host, plan: ^fp.Plan, caps: fp.Capabilities, cfg: fr.Run_Config, strict: bool, a: mem.Allocator, windows: bool, completed: ^bool = nil) -> int {
	// Refused before the driver, the signals or any child exist, in one line
	// for both the strict and the plain form.
	if cfg.grant != nil {
		if r := local.access_refusal(plan, cfg.grant); r.refused { return access_line(h, r) }
	}
	driver := h.driver(h.ctx, cfg.grant)
	if !h.arm(h.ctx) { return report_run_code(h, .Io) }
	observations: local.Observations
	res: fr.Run_Result
	ediag: fp.Diagnostic
	if windows {
		res, ediag = local.execute_windows(plan, caps, cfg, driver, &observations, a)
	} else {
		res, ediag = local.execute(plan, caps, cfg, driver, &observations, a)
	}
	h.disarm(h.ctx)
	if ediag.code != .None { return diag_fail_run(h, ediag, strict) }
	fr.note_joined_completion(completed, &res)

	if res.code != .None {
		c := res.code
		fr.run_result_release(&res)
		return report_run_code(h, c)
	}
	if cfg.usage != nil {
		// The summary precedes the answer. An accounting defect or a failed
		// write suppresses stdout and never replays the summary.
		line_buf: [flowusage.MAX_LINE]u8
		line, ucode := flowusage.summary_line(cfg.usage, cfg.run_id, line_buf[:], a)
		if ucode != .None {
			fr.run_result_release(&res)
			return report_run_code(h, ucode)
		}
		if !write_all(h, .Err, line) {
			fr.run_result_release(&res)
			return report_run_code(h, .Write_Failed)
		}
	}
	out_ok := write_all(h, .Out, string(fr.result_bytes(&res))) && write_all(h, .Out, "\n")
	fr.run_result_release(&res)
	if !out_ok { return report_run_code(h, .Write_Failed) }
	return 0
}

// `tail` is argv after `workflow validate`. Closed to the checked window form.
execute_validate :: proc(h: Host, tail: []string, a: mem.Allocator) -> int {
	return validate_body(h, tail, a, false)
}

// Additive explicit opt in for the standalone validate path.
execute_validate_windows :: proc(h: Host, tail: []string, a: mem.Allocator) -> int {
	return validate_body(h, tail, a, true)
}

@(private)
validate_body :: proc(h: Host, tail: []string, a: mem.Allocator, windows: bool) -> int {
	if len(tail) == 1 && tail[0] == "--help" {
		if !write_all(h, .Out, VALIDATE_HELP_TEXT) { return workflow_line(h, "write_failed", 1) }
		return 0
	}
	file, check_agent, ok := parse_validate_tail(tail)
	if !ok { return workflow_line(h, "usage", 2) }
	if len(file) > fr.MAX_PATH_BYTES { return workflow_line(h, "io", 1) }

	snap := h.snapshot_strict(h.ctx, file, a)
	switch snap.status {
	case .Ok:
	case .Io:            return workflow_line(h, "io", 1)
	case .Out_Of_Memory: return workflow_line(h, "out_of_memory", 1)
	case .Limit:         return strict_line(h, ph.limit_diagnostic())
	}
	plan, diag := open_for(snap.bytes, ph.validation_caps(check_agent), a, windows)
	wipe_snapshot(snap, a)
	if diag.code != .None { return strict_line(h, diag) }

	s, sok := fp.summary(&plan)
	// Built before release: the node IDs borrow the plan.
	access: Report
	_, made := strings.builder_init(&access.text, a)
	access.short = made != nil
	defer strings.builder_destroy(&access.text)
	if sok {
		for i in 0 ..< s.nodes {
			n, found := fp.node(&plan, fp.Node_Index(i))
			if !found { sok = false; break }
			if n.kind != .Agent { continue }
			report_add(&access, ",\"agentAccess\":[" if strings.builder_len(access.text) == 0 else ",")
			report_add(&access, "{\"node\":\"")
			report_add(&access, n.id)
			report_add(&access, "\",\"agentSandbox\":\"")
			report_add(&access, agentaccess.name(n.access.level))
			report_add(&access, "\",\"source\":\"")
			report_add(&access, agentaccess.source_name(n.access.source))
			report_add(&access, "\"}")
		}
		if strings.builder_len(access.text) != 0 { report_add(&access, "]") }
		// Present only when the plan runs a command.
		commands := false
		for i in 0 ..< s.nodes {
			n, found := fp.node(&plan, fp.Node_Index(i))
			if !found { sok = false; break }
			view, is_command := fp.command(&plan, fp.Node_Index(i))
			if !is_command { continue }
			report_add(&access, ",\"commandSteps\":[" if !commands else ",")
			commands = true
			report_add(&access, "{\"node\":\"")
			report_add(&access, n.id)
			report_add(&access, "\",\"output\":\"")
			switch view.output {
			case .Stdout: report_add(&access, "stdout")
			case .Status: report_add(&access, "status")
			case .Report: report_add(&access, "report")
			}
			report_add(&access, "\",\"accept\":\"")
			report_add(&access, "any" if view.accept_any else "success")
			report_add(&access, "\",\"repeatable\":")
			report_add(&access, "true}" if view.repeatable else "false}")
		}
		if commands { report_add(&access, "]") }
		sok = sok && write_step_kinds(&access, &plan, s.nodes)
	}
	fp.release(&plan)
	if !sok { return workflow_line(h, "internal", 1) }
	if access.short { return workflow_line(h, "out_of_memory", 1) }
	buf: [512]u8
	n := copy(buf[:], "{\"revision\":\"")
	rev: [64]u8
	inst: [64]u8
	_ = ph.hex32(rev[:], s.revision)
	_ = ph.hex32(inst[:], s.instance)
	n += copy(buf[n:], rev[:])
	n += copy(buf[n:], "\",\"instance\":\"")
	n += copy(buf[n:], inst[:])
	n += copy(buf[n:], "\",\"maxIssues\":")
	tmp: [20]u8
	ti := len(tmp)
	v := int(s.max_issues)
	for {
		ti -= 1
		tmp[ti] = u8('0' + v % 10)
		v /= 10
		if v == 0 { break }
	}
	n += copy(buf[n:], tmp[ti:])
	// One line: the fixed head, then the agent levels of the compiled plan.
	line, err := strings.concatenate({string(buf[:n]), strings.to_string(access.text), "}\n"}, a)
	if err != nil { return workflow_line(h, "out_of_memory", 1) }
	defer delete(line, a)
	if !write_all(h, .Out, line) { return workflow_line(h, "write_failed", 1) }
	return 0
}
