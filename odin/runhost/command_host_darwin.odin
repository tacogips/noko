package runhost

// The command effect of the coordinator: startup secrets, the stable request of
// one live command, its worker and the failure views
// (docs/migration/noko-command-steps.md sections 6.5 and 8).

import "core:mem"
import "core:strings"
import "core:sys/posix"
import cr "../commandrun"
import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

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
	schema:   string, // borrows the admitted plan, as argv does, through worker join
	capture:  cr.Capture,
	change:   ^Change_Slot,
	tracked:  bool,
	mixed_launch: Maybe(Mixed_Launch_Command),
}

@(private)
Command_Session :: struct {
	secrets: [dynamic]Secret,
	table:   ^Change_Table,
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
	if s.command.table != nil {
		mem.zero_explicit(s.command.table,size_of(Change_Table))
		free(s.command.table,s.a)
		s.command.table = nil
	}
	for slot in s.command.slots {
		if slot != nil {
			if slot.change != nil {
				mem.zero_explicit(slot.change,size_of(Change_Slot))
				free(slot.change,s.a)
			}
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

@(private)
Secret_Fault :: enum u8 {None, Missing, Invalid, Out_Of_Memory}

@(private)
secret_fault_code :: proc(fault: Secret_Fault) -> string {
	switch fault {
	case .None:          return ""
	case .Missing:       return "secret_missing"
	case .Invalid:       return "secret_invalid"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "internal"
}

// Reads one variable of noko's own environment into `list`, which then owns a
// copy of the name and of the value; command_release and container_release
// wipe and free their own list. Room for the entry and the name are made before
// the value is copied, so a refusal never leaves a copy of a value behind.
@(private)
secret_take :: proc(list: ^[dynamic]Secret, variable: string, a: mem.Allocator) -> Secret_Fault {
	key: [1024]u8
	if len(variable) == 0 || len(variable) >= len(key) {return .Missing}
	copy(key[:], variable)
	// lifetime: the environment owns these bytes; they are copied before return.
	found := posix.getenv(cstring(raw_data(key[:])))
	if found == nil {return .Missing}
	text := string(found)
	if len(text) < SECRET_MIN || len(text) > cr.MAX_SECRET {return .Invalid}
	if reserve(list, len(list) + 1) != nil {return .Out_Of_Memory}
	name, name_err := strings.clone(variable, a)
	if name_err != nil {return .Out_Of_Memory}
	value, value_err := strings.clone(text, a)
	if value_err != nil {
		delete(name, a)
		return .Out_Of_Memory
	}
	// Cannot fail: the room was reserved above.
	append(list, Secret{name, value})
	return .None
}

// The refusal of one secret. It names the node and the variable, never a value.
@(private)
report_secret_fault :: proc(out: ^Report, handle: ^fpl.Plan, index: fpl.Node_Index, variable: string, fault: Secret_Fault) {
	report_error(out, secret_fault_code(fault))
	if fault == .Out_Of_Memory {return}
	node, _ := fpl.node(handle, index)
	out.command.set = true
	out.command.node_len = copy(out.command.node[:], node.id)
	out.command.name_len = copy(out.command.name[:], variable)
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
		if _, tracked := fpl.command_change_tracking(handle,index); tracked {
			if _, allowed := command_change_grant(handle,index,s.req); !allowed {
				report_error(out,"command_change_binding")
				return false
			}
		}
		for k in 0 ..< view.env {
			entry, known := fpl.command_env(handle, index, k)
			if !known {
				report_error(out, "internal")
				return false
			}
			if !entry.is_secret {continue}
			if _, seen := secret_value(s, entry.secret); seen {continue}
			if fault := secret_take(&s.command.secrets, entry.secret, s.a); fault != .None {
				report_secret_fault(out, handle, index, entry.secret, fault)
				return false
			}
		}
	}
	return true
}

@(private)
command_cwd :: proc(dir, relative: string, buf: []u8) -> (string, bool) {
	if len(dir) > len(buf) {return "", false}
	n := copy(buf, dir)
	if relative != "" {
		if n + 1 + len(relative) > len(buf) {return "", false}
		if dir != "/" {n += copy(buf[n:], "/")}
		n += copy(buf[n:], relative)
	}
	return string(buf[:n]), true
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
	schema, valid := fpl.command_stdout_schema(handle, sv.node)
	if !valid {return false}
	slot.schema = schema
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
	cwd, ready := command_cwd(s.req.command_dir, view.cwd, slot.cwd[:])
	if !ready {return false}
	slot.request = {argv = slot.argv[:view.args], cwd = cwd, env = slot.env[:view.env]}
	if s.mixed_launch != nil {
		frozen, known := s.mixed_launch.intent.mixed.?
		if !known {return false}
		pin, ok := launch_mixed_command(s)
		if !ok || pin != frozen.command {return false}
		slot.request.pin = {s.req.command_dir, pin.root, pin.cwd}
		slot.mixed_launch = pin
	}
	slot.limits = {timeout_ms = u64(view.timeout_ms), grace_ms = cr.DEFAULT_GRACE_MS, hello_ms = cr.DEFAULT_HELLO_MS}
	switch view.output {
	case .Stdout: slot.form = .Stdout
	case .Status: slot.form = .Status
	case .Report: slot.form = .Report
	}
	slot.accept = view.accept_any
	tracking, tracked := fpl.command_change_tracking(handle,sv.node)
	slot.tracked = tracked
	if tracked {
		if slot.change == nil {
			change, err := new(Change_Slot,s.a)
			if err != nil {return false}
			slot.change = change
		}
		mem.zero_explicit(slot.change,size_of(Change_Slot))
		if binding, allowed := command_change_grant(handle,sv.node,s.req); allowed && u32(binding.worker) == step {
			slot.change.ready = change_prepare(s,binding,tracking,view.cwd,slot.change)
		}
	}
	return true
}

// Runs on the job's worker thread.
@(private)
command_work :: proc(ctx: rawptr, job: ^fr.Job) {
	slot := (^Command_Slot)(ctx)
	if slot.tracked {
		change_work(slot,job)
		return
	}
	request := slot.request
	if pin, pinned := slot.mixed_launch.?; pinned {
		file, digest, ready := launch_mixed_executable(request.argv[0])
		if !ready || file != pin.file || digest != pin.digest {
			fr.job_command_lost(job, true)
			return
		}
	}
	request.stdin = transmute([]u8)job.eff.input
	end, status := cr.run(string(slot.guard[:slot.guard_n]), request, slot.limits, fr.job_cancelled, job, &slot.capture, slot.a)
	defer mem.zero_explicit(&slot.capture, size_of(cr.Capture))
	switch status {
	case .Not_Launched: fr.job_command_lost(job, true)
	case .Lost: fr.job_command_lost(job, false)
	case .Cancelled: fr.job_command_stopped(job)
	case .Ended:
		result: [cr.RESULT_BYTES]u8
		defer mem.zero_explicit(&result, size_of(result))
		n, failed, ok := cr.settle_result(result[:], slot.form, slot.accept, end, &slot.capture,
			slot.schema, slot.hidden[:slot.n_hidden], slot.a)
		if !ok {
			fr.job_command_lost(job, false)
			return
		}
		fr.job_command_done(job, result[:n], failed)
	}
}

// The report of a failed step, without its output, for every view. In a run with
// commands every failure that names evidence has it stored, so evidence that
// cannot be read or shown is a reason, never a shorter list. A failure without
// evidence has no row.
@(private)
fill_command_failures :: proc(s: ^Session, v: ^View) -> st.Reason {
	if !s.header.commands || s.plan == nil {return .None}
	for i in 0 ..< v.receipt_count {
		r := v.receipts[i]
		if r.disposition != .Failure || r.output.size == 0 || v.failure_count >= len(v.failures) {
			continue
		}
		if r.output.size > fr.MAX_TEXT_BYTES || int(r.ticket.step) >= s.plan.n_steps {
			return .Bad_Result
		}
		key := rs.Key{identity = v.identity, ticket = r.ticket, attempt = r.attempt}
		buf: [fr.MAX_TEXT_BYTES]u8
		n, reason := result_reader(&s.result_ctx, key, r.output, buf[:])
		if reason != .None {return reason}
		if n < 0 || n > len(buf) || ref_of(buf[:n]) != r.output {return .Bad_Result}
		row := &v.failures[v.failure_count]
		kind := fr.plan_node_kind(s.plan, r.ticket.step)
		// A known fan-out refusal is shown whole.
		fanout := s.header.dynamic_items && fanout_failure_visible(s.plan, r.ticket, buf[:n])
		m: int
		ok: bool
		if fanout {
			m = copy(row.text[:], buf[:n])
			ok = m == n
		} else {
			m, ok = step_failure_text(kind, buf[:n], row.text[:])
		}
		if !ok {return .Bad_Result}
		row.fanout = fanout
		row.key = key
		row.kind = kind
		row.n = m
		v.failure_count += 1
	}
	return .None
}
