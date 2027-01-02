#+build darwin
package runhost

// Host lifecycle of the durable window mode
// (docs/migration/noko-window-durable.md, Admission and pinning and One
// committed cursor). Create runs here and reopen runs in window_session.odin.
//
// Create order, every step before the next
//   1  window_admit_run  one snapshot, checked compile, typed projection, grant
//   2  root, signals, clock, owner, fresh directory names
//   3  window_seal       header and NOKOWIN1 binding over the exact snapshot bytes
//   4  stage source then binding, release the snapshot
//   5  window_journal_create and its first confirmed receipt
//   6  window_drive      the per-attempt driver, then the closed report
// Nothing durable exists before step 3 succeeds. A failure after step 2 leaves at
// most the empty host directory, as the standalone create does.
//
// Ownership. The pin is released last and the journal first, both before the
// session cleanup of execute. The driver owns the effect pool of its call.

import local "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import "core:mem"

// Fresh create of one window run. The snapshot is in s.source.
@(private)
window_run :: proc(s: ^Session, out: ^Report) {
	req := s.req
	pin, pcode := window_admit_run(s.source, req, s.a)
	if pcode != .None {
		report_error(out, fr.code_text(pcode))
		return
	}
	defer window_pin_release(&pin)
	// Levels are fixed and checked against the grant before anything durable.
	owned, has_view := local.window_owner_view(&pin.owner)
	if !has_view {
		report_error(out, "internal")
		return
	}
	s.rule = ACCESS_CREATE_RULE
	apply_access_rule(owned.plan, s.rule)
	s.window_plan = owned.plan
	defer s.window_plan = nil
	if req.has_grant {
		if r := fr.grant_access_check(owned.plan, &req.grant); r.refused {
			report_access(out, r)
			return
		}
	}
	root_fd, device, inode, wreason := walk_root(req.root)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	if s.platform.arm != nil {
		if !s.platform.arm(s.platform.ctx) {
			report_error(out, "io")
			return
		}
		s.armed = true
	}
	now, ok_now := now_of(s.platform)
	boot, ok_boot := boot_of(s.platform)
	if !ok_now || !ok_boot {
		report_error(out, "clock")
		return
	}
	s.boot = boot
	s.identity = {run_id = req.run_id}
	if ist := acquire_owner(s); ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	idname := id_hex(req.run_id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	hname := string(hname_arr[:])
	if exists, uncertain := entry_exists(s.root_fd, hname); exists || uncertain {
		set_store_error(out, .Stale, .Reserve)
		return
	}
	if exists, uncertain := entry_exists(s.root_fd, string(idname[:])); exists || uncertain {
		set_store_error(out, .Stale, .Reserve)
		return
	}
	seal, sealed := window_seal(&pin, s.source, req, boot, now)
	if !sealed {
		report_error(out, "internal_validate")
		return
	}
	host_fd, mreason := make_host_dir(s.root_fd, hname)
	if mreason != .None {
		set_store_error(out, mreason, .Reserve)
		return
	}
	s.host_fd = host_fd
	s.header, s.identity, s.binding_bytes, s.binding_fp = seal.header, seal.header.identity, seal.binding, seal.grant_fp
	s.has_grant, s.grant = req.has_grant, req.grant
	s.result_ctx = {host_fd = host_fd, device = device, identity = s.identity}
	if r := write_immutable(host_fd, "source", s.source, device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	if r := write_immutable(host_fd, "binding", seal.binding[:], device); r != .None {
		set_store_error(out, r, .Stage)
		return
	}
	window_release_snapshot(s)
	view, vok := local.window_owner_view(&pin.owner)
	if !vok {
		report_error(out, "internal")
		return
	}
	j: Window_Journal
	defer window_journal_release(&j)
	if !window_journal_init(&j, s, view, s.a) {
		report_error(out, "out_of_memory")
		return
	}
	if !window_journal_create(&j) {
		window_report_stop(s, out)
		return
	}
	window_report(s, out, window_drive(&j, &pin, seal.grant_fp))
}

// The frozen snapshot is staged, so its backing is wiped and released once.
@(private)
window_release_snapshot :: proc(s: ^Session) {
	if s.source_backing != nil {
		mem.zero_explicit(raw_data(s.source_backing), len(s.source_backing))
		delete(s.source_backing, s.a)
		s.source_backing = nil
	}
	s.source = nil
}

// An error already reported by the journal or the driver is kept. Anything else
// becomes a closed internal error so no run ever reports success by silence.
@(private)
window_report_stop :: proc(s: ^Session, out: ^Report) {
	if out.kind != .Error {
		set_store_error(out, .Invalid, .Validate)
	}
}

// Closed report of one drive. The head is the confirmed one in every case.
@(private)
window_report :: proc(s: ^Session, out: ^Report, result: Window_Drive) {
	switch result {
	case .Terminal, .Recovered:
		if out.kind != .Error {
			fill_view(s, out)
		}
	case .Denied, .Stopped, .Failed:
		window_report_stop(s, out)
	}
}

// Stop only, no launch. Used by cancel and by grant free safety recovery. Recovery
// replaces Reserved attempts or freezes an unresolved Dispatch, then one Poll
// commits whichever stop wins from a fresh sample. Nothing here mints a right.
@(private)
window_stop_only :: proc(j: ^Window_Journal, sample: rs.Sample, lost: bool, out: ^Report) {
	s := j.s
	if s.owner_live && s.owner.recovery_required {
		adv := window_journal_recover(j, sample, lost)
		if adv == .Error || adv == .Unknown || adv == .Stale {
			if adv == .Stale {
				report_error(out, "internal")
			}
			window_report_stop(s, out)
			return
		}
	}
	if !is_terminal(s) {
		adv := window_journal_advance(j, sample, {event = {op = .Poll}}, lost)
		if adv == .Error || adv == .Unknown || adv == .Stale {
			if adv == .Stale {
				report_error(out, "internal")
			}
			window_report_stop(s, out)
			return
		}
	}
	if is_terminal(s) {
		fill_view(s, out)
		return
	}
	report_error(out, "internal")
}
