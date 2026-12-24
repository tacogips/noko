package runhost

// Reopen side of the durable window mode. Reads the pinned source from the
// host directory, never from a caller FILE, and verifies the pin before any
// other step. Create lives in window_host.odin. Status, cancel and resume run
// through the window journal and the per-attempt driver from here.

import local "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"

// Reads host/source and unseals the binding. On failure exactly one of the
// returned reason or code describes it, and nothing stays allocated.
@(private)
window_read_pin :: proc(s: ^Session, binding: []u8) -> (re: Window_Reopened, reason: st.Reason, code: fr.Code, ok: bool) {
	buf, err := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if err != nil {
		return {}, .None, .Out_Of_Memory, false
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, s.a)
	}
	n, rreason := read_private_file(s.host_fd, "source", buf, 0, s.device)
	if rreason != .None {
		return {}, rreason, .None, false
	}
	fail: Window_Fail
	re, fail, code = window_unseal(binding, buf[:n], s.req.run_id, s.a)
	switch fail {
	case .None: return re, .None, .None, true
	case .Binding, .Source: return {}, .Corrupt, .None, false
	case .Identity: return {}, .Identity_Mismatch, .None, false
	case .Policy: return {}, .Policy, .None, false
	case .Plan: return {}, .None, code, false
	}
	return {}, .Corrupt, .None, false
}

@(private)
window_report_failure :: proc(out: ^Report, reason: st.Reason, code: fr.Code) {
	if code != .None {
		report_error(out, fr.code_text(code))
		return
	}
	set_store_error(out, reason, .Validate)
}

// Called by execute_reopen for a window binding after the mode agrees. Order is
// pin, fresh authority, verified rebuild, guarded receipt repair, then one of
//   status  the confirmed head, no write at all
//   cancel  stop only, never a launch, no grant
//   resume  a granted or pure plan drives on. A plan with agents and no grant
//           may only commit a winning stop and otherwise stays denied
@(private)
window_reopen :: proc(s: ^Session, out: ^Report, binding: []u8) {
	re, reason, code, ok := window_read_pin(s, binding)
	if !ok {
		window_report_failure(out, reason, code)
		return
	}
	pin := re.pin
	defer window_pin_release(&pin)
	req := s.req
	auth := Window_Authority.Absent
	if req.op == .Resume {
		auth = window_resume_authority(&pin, re.grant_fp, req.has_grant, req.grant)
		if auth == .Denied {
			report_error(out, "denied")
			return
		}
	}
	s.boot, s.header, s.identity, s.binding_fp = re.boot, re.header, re.header.identity, re.grant_fp
	copy(s.binding_bytes[:], binding)
	s.result_ctx = {host_fd = s.host_fd, device = s.device, identity = s.identity}
	view, vok := local.window_owner_view(&pin.owner)
	if !vok {
		report_error(out, "internal")
		return
	}
	s.rule = re.rule
	apply_access_rule(view.plan, s.rule)
	s.window_plan = view.plan
	defer s.window_plan = nil
	// Before any repair or child.
	if auth == .Granted {
		grant := req.grant
		if r := fr.grant_access_check(view.plan, &grant); r.refused {
			report_access(out, r)
			return
		}
	}
	j: Window_Journal
	defer window_journal_release(&j)
	if !window_journal_init(&j, s, view, s.a) {
		report_error(out, "out_of_memory")
		return
	}
	if !window_journal_reopen(&j) {
		window_report_stop(s, out)
		return
	}
	if req.op == .Status {
		fill_view(s, out)
		return
	}
	launch := req.op == .Resume && (auth == .Granted || auth == .Pure)
	sample: rs.Sample
	lost: bool
	if !launch && !is_terminal(s) {
		// One sample authorizes and then drives the stop. A denied resume
		// returns before any write, including the receipt repair.
		// Cancel must be visible to the sample that drives the stop.
		if req.op == .Cancel {
			s.force_cancel = true
		}
		sample, lost = current_sample(s)
		if req.op == .Resume && !safety_only(s, sample, lost) {
			report_error(out, "denied")
			return
		}
	}
	if !window_journal_repair_receipt(&j) {
		window_report_stop(s, out)
		return
	}
	if is_terminal(s) {
		fill_view(s, out)
		return
	}
	if req.op == .Cancel {
		s.force_cancel = true
	}
	if !launch {
		window_stop_only(&j, sample, lost, out)
		return
	}
	if auth == .Granted {
		s.has_grant, s.grant = true, req.grant
	}
	window_report(s, out, window_drive(&j, &pin, re.grant_fp))
}

// Called by cancel_busy for a window binding. Verifies the pin only.
@(private)
window_check_pin :: proc(s: ^Session, out: ^Report, binding: []u8) -> bool {
	re, reason, code, ok := window_read_pin(s, binding)
	if !ok {
		window_report_failure(out, reason, code)
		return false
	}
	window_pin_release(&re.pin)
	return true
}
