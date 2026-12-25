package runhost

// The command effect of the coordinator: startup secrets, the stable request of
// one live command, its worker and the failure views
// (docs/migration/noko-command-steps.md sections 6.5 and 8).

import "core:mem"
import "core:os"
import "core:strings"
import cr "../commandrun"
import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"

@(private)
SECRET_MIN :: 8

// The values of the named variables of noko's own environment, read once.
@(private)
Secret :: struct {name, value: string}

@(private)
Command_Slot :: struct {
	a:        mem.Allocator,
	guard:    [1100]u8,
	guard_n:  int,
	argv:     [fpl.MAX_COMMAND_ARGS]string,
	env:      [fpl.MAX_COMMAND_ENV]cr.Env_Entry,
	hidden:   [fpl.MAX_COMMAND_ENV]string,
	cwd:      [2200]u8,
	request:  cr.Request,
	n_hidden: int,
	limits:   cr.Limits,
	form:     cr.Form,
	accept:   bool,
	capture:  cr.Capture,
}

@(private)
Command_Session :: struct {
	granted: bool, // the matching --commands grant of this process
	secrets: [dynamic]Secret,
	slots:   [fr.MAX_CONCURRENCY]^Command_Slot,
}

@(private)
command_release :: proc(s: ^Session) {
	for secret in s.command.secrets {
		if len(secret.value) > 0 {
			mem.zero_explicit(raw_data(secret.value), len(secret.value))
		}
		delete(secret.value, s.a)
		delete(secret.name, s.a)
	}
	delete(s.command.secrets)
	s.command.secrets = nil
	for slot in s.command.slots {
		if slot != nil {
			mem.zero_explicit(slot, size_of(Command_Slot))
			free(slot, s.a)
		}
	}
	s.command.slots = {}
}

@(private)
secret_value :: proc(s: ^Session, name: string) -> (string, bool) {
	for secret in s.command.secrets {
		if secret.name == name {return secret.value, true}
	}
	return "", false
}

// Every secret of every command node, before the first directory or write of a
// run that may launch. A missing or unusable variable names node and variable
// only.
@(private)
command_secrets :: proc(s: ^Session, out: ^Report) -> bool {
	plan := s.plan
	if plan == nil || plan.commands == 0 {return true}
	if !s.admitted.has {
		report_error(out, "internal")
		return false
	}
	s.command.secrets = make([dynamic]Secret, s.a)
	handle := &s.admitted.handle
	for i in 0 ..< plan.n_nodes {
		index := fpl.Node_Index(i)
		view, is_command := fpl.command(handle, index)
		if !is_command {continue}
		for k in 0 ..< view.env {
			entry, known := fpl.command_env(handle, index, k)
			if !known {
				report_error(out, "internal")
				return false
			}
			if !entry.is_secret {continue}
			if _, seen := secret_value(s, entry.secret); seen {continue}
			value, found := os.lookup_env_alloc(entry.secret, s.a)
			code := ""
			if !found {
				code = "secret_missing"
			} else if len(value) < SECRET_MIN || len(value) > cr.MAX_SECRET {
				mem.zero_explicit(raw_data(value), len(value))
				delete(value, s.a)
				code = "secret_invalid"
			}
			if code != "" {
				report_error(out, code)
				node, _ := fpl.node(handle, index)
				out.command.set = true
				out.command.node_len = copy(out.command.node[:], node.id)
				out.command.name_len = copy(out.command.name[:], entry.secret)
				return false
			}
			name, _ := strings.clone(entry.secret, s.a)
			append(&s.command.secrets, Secret{name, value})
		}
	}
	return true
}

// Fills the stable request of one dispatched command step. The input is the
// pool's own stable copy, taken as stdin by the worker.
@(private)
command_prepare :: proc(s: ^Session, slot_idx: int, step: u32) -> bool {
	if !s.admitted.has {return false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(step))
	if !found {return false}
	view, is_command := fpl.command(handle, sv.node)
	if !is_command {return false}
	slot := s.command.slots[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Command_Slot, s.a)
		if err != nil {return false}
		s.command.slots[slot_idx] = slot
	}
	slot.a = s.a
	exe := cr.self_path(&slot.guard)
	if exe == "" {return false}
	slot.guard_n = len(exe)
	for k in 0 ..< view.args {
		arg, ok := fpl.command_arg(handle, sv.node, k)
		if !ok {return false}
		slot.argv[k] = arg
	}
	slot.n_hidden = 0
	for k in 0 ..< view.env {
		entry, ok := fpl.command_env(handle, sv.node, k)
		if !ok {return false}
		value := entry.value
		if entry.is_secret {
			value, ok = secret_value(s, entry.secret)
			if !ok {return false}
			slot.hidden[slot.n_hidden] = value
			slot.n_hidden += 1
		}
		slot.env[k] = {entry.name, value}
	}
	dir := s.req.command_dir
	n := copy(slot.cwd[:], dir)
	if view.cwd != "" {
		if n + 1 + len(view.cwd) > len(slot.cwd) {return false}
		if dir != "/" {n += copy(slot.cwd[n:], "/")}
		n += copy(slot.cwd[n:], view.cwd)
	}
	slot.request = {argv = slot.argv[:view.args], cwd = string(slot.cwd[:n]), env = slot.env[:view.env]}
	slot.limits = {timeout_ms = u64(view.timeout_ms), grace_ms = cr.DEFAULT_GRACE_MS, hello_ms = cr.DEFAULT_HELLO_MS}
	switch view.output {
	case .Stdout: slot.form = .Stdout
	case .Status: slot.form = .Status
	case .Report: slot.form = .Report
	}
	slot.accept = view.accept_any
	return true
}

// Runs on the job's worker thread.
@(private)
command_work :: proc(ctx: rawptr, job: ^fr.Job) {
	slot := (^Command_Slot)(ctx)
	request := slot.request
	request.stdin = transmute([]u8)job.eff.input
	end, status := cr.run(string(slot.guard[:slot.guard_n]), request, slot.limits, fr.job_cancelled, job, &slot.capture, slot.a)
	defer mem.zero_explicit(&slot.capture, size_of(cr.Capture))
	switch status {
	case .Not_Launched: fr.job_command_lost(job, true)
	case .Lost: fr.job_command_lost(job, false)
	case .Cancelled: fr.job_command_stopped(job)
	case .Ended:
		cr.mask_secrets(&slot.capture, slot.hidden[:slot.n_hidden])
		result: [cr.RESULT_BYTES]u8
		defer mem.zero_explicit(&result, size_of(result))
		n, failed, ok := cr.render_result(result[:], slot.form, slot.accept, end, &slot.capture)
		if !ok {
			fr.job_command_lost(job, false)
			return
		}
		fr.job_command_done(job, result[:n], failed)
	}
}

// The report of a failed step, without its output, for every view.
@(private)
fill_command_failures :: proc(s: ^Session, v: ^View) {
	if !s.header.commands || s.plan == nil {return}
	for i in 0 ..< v.receipt_count {
		r := v.receipts[i]
		if r.disposition != .Failure || r.output.size == 0 || r.output.size > fr.MAX_TEXT_BYTES ||
		   v.failure_count >= len(v.failures) || int(r.ticket.step) >= s.plan.n_steps {
			continue
		}
		key := rs.Key{identity = v.identity, ticket = r.ticket, attempt = r.attempt}
		buf: [fr.MAX_TEXT_BYTES]u8
		n, reason := result_reader(&s.result_ctx, key, r.output, buf[:])
		if reason != .None || n < 0 || n > len(buf) || ref_of(buf[:n]) != r.output {continue}
		row := &v.failures[v.failure_count]
		kind := fr.plan_node_kind(s.plan, r.ticket.step)
		// A fan-out refusal is one of seven constants and is shown whole.
		fanout := s.header.dynamic_items && fr.items_failure_known(buf[:n])
		m: int
		ok: bool
		if fanout {
			m = copy(row.text[:], buf[:n])
			ok = m == n
		} else {
			m, ok = step_failure_text(kind, buf[:n], row.text[:])
		}
		if !ok {continue}
		row.fanout = fanout
		row.key = key
		row.kind = kind
		row.n = m
		v.failure_count += 1
	}
}
