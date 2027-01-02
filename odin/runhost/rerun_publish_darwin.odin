#+build darwin
package runhost

// Durable publication of a derived child. Everything the child needs is staged
// under its own host directory before runstore publishes the initial selected
// image, and only that publication makes the child runnable. The names are
// permanent. A failure after a reservation leaves them in place and nothing
// here ever removes, promotes or reuses them.
//
// Order of writes under the private root, each synced before the next:
//   h-CHILD directory, source, lineage manifest, binding, then the journal
//   directory and the initial image through runstore.create_derived.
// A reader that finds a binding without its manifest, or a manifest that does
// not match the binding, refuses through derived_binding_check.

import re "../rerunevidence"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import tr "../typedrun"
import "base:runtime"

// Large state of one derive. The caller allocator owns it and the derive zeroes
// it before release. The seed borrows from `derived`, so the value stays put.
@(private)
Derive_Work :: struct {
	derived:        Derived_Seed,
	lineage:        Lineage,
	manifest:       [LINEAGE_BYTES]u8,
	parent_binding: [BINDING_BYTES]u8,
	source:         [fr.MAX_INPUT_BYTES]u8,
	source_len:     int,
	prefix:         ^Prefix_Checked,
	prefix_req:     Select_Request,
	prefix_decision: tr.Rerun_Decision,
	recheck:        [fr.MAX_INPUT_BYTES]u8,
}

// Both permanent names of the child must be absent. An uncertain look counts
// as present, so nothing is created on a doubt.
@(private)
publish_names_free :: proc(root_fd: i32, host_name, journal_name: string) -> bool {
	for name in ([2]string{host_name, journal_name}) {
		if exists, uncertain := entry_exists(root_fd, name); exists || uncertain {return false}
	}
	return true
}

@(private)
publish_stage :: proc(s: ^Session, w: ^Derive_Work) -> st.Reason {
	if r := write_immutable(s.host_fd, "source", w.source[:w.source_len], s.device); r != .None {return r}
	if rerun_fault("rerun_failed_sync") {return .IO}
	if r := write_immutable(s.host_fd, LINEAGE_NAME, w.manifest[:], s.device); r != .None {return r}
	if s.rguard != nil && s.rguard.identity != nil && !identity_write(s.root_fd, s.host_fd, s.device, s.rguard.identity) {return .IO}
	return write_immutable(s.host_fd, "binding", s.binding_bytes[:], s.device)
}

@(private)
Prefix_Publish_Check :: struct {
	s: ^Session,
	w: ^Derive_Work,
	host_name, journal_name: string,
	raw: [BINDING_BYTES]u8,
	manifest: [LINEAGE_BYTES]u8,
	identity: Identity_Record,
	source_fd, binding_fd, manifest_fd, identity_fd: i32,
	reason: st.Reason,
	saved: runtime.Context,
	checks: int,
}

@(private)
prefix_live :: proc(s: ^Session) -> bool {
	g := s.rguard
	if g == nil {return false}
	p, ok := g.prefix.?
	if !ok || p.live == nil || !p.live(g.admit_ctx) || g.admissions != 1 ||
	   (s.platform.signalled != nil && s.platform.signalled(s.platform.ctx)) {
		return false
	}
	now, clock_ok := now_of(s.platform)
	return clock_ok && now >= s.header.start_ms && now - s.header.start_ms < s.header.deadline_ms
}

@(private)
prefix_publish_authority :: proc(s: ^Session, w: ^Derive_Work, vacant: bool) -> st.Reason {
	if !prefix_live(s) {return .Cancelled}
	ancestors := prefix_unchanged(w.prefix, w.prefix_req, w.recheck[:])
	evidence := w.prefix.evidence
	evidence.owner = st.owner_bound(&s.owner, s.token) == .None
	if !re.prefix_fence(ancestors, evidence.owner, prefix_live(s), vacant) {return .Stale}
	staged := w.lineage.prefix
	actual: tr.Prefix_Order
	if staged.count > tr.PREFIX_MAX {return .Bad_Result}
	actual.count = staged.count
	for i in 0 ..< int(staged.count) {
		actual.steps[i] = staged.rows[i].key.ticket.step
	}
	if _, allowed := tr.prefix_publication(w.prefix_decision, evidence, staged == w.prefix.witness,
		vacant, w.prefix.order, actual); !allowed {
		return .Bad_Result
	}
	return .None
}

@(private)
prefix_publish_pin :: proc(c: ^Prefix_Publish_Check) -> st.Reason {
	s, w := c.s, c.w
	g := s.rguard
	if g == nil || g.identity == nil {return .Invalid}
	reason: st.Reason
	source := w.recheck[:w.source_len]
	c.source_fd, reason = session_open_file(s.host_fd, "source", s.device, source)
	if reason != .None {return reason}
	if string(source) != string(w.source[:w.source_len]) {return .Bad_Result}
	c.binding_fd, reason = session_open_file(s.host_fd, "binding", s.device, c.raw[:])
	if reason != .None {return reason}
	c.manifest_fd, reason = session_open_file(s.host_fd, LINEAGE_NAME, s.device, c.manifest[:])
	if reason != .None {return reason}
	c.identity_fd, reason = session_open_file(s.host_fd, IDENTITY_NAME, s.device, c.identity[:])
	if reason != .None {return reason}
	if c.raw != s.binding_bytes || c.manifest != w.manifest || c.identity != w.prefix.id {
		return .Bad_Result
	}
	return .None
}

when ODIN_TEST {
	@(private, thread_local)
	prefix_before_select_test: proc(ctx: rawptr)
	@(private, thread_local)
	prefix_before_select_test_ctx: rawptr
}

@(private)
prefix_publish_cancel :: proc "contextless" (ctx: rawptr) -> bool {
	c := (^Prefix_Publish_Check)(ctx)
	if c == nil {return true}
	context = c.saved
	s, w := c.s, c.w
	if c.reason != .None {return true}
	// A revision-one image has two stream cancellation samples. The
	// third call follows the store's own final destination checks.
	when RUNHOST_DRIVER || ODIN_TEST {c.checks += 1}
	when ODIN_TEST {
		if c.checks == 3 && prefix_before_select_test != nil {
			prefix_before_select_test(prefix_before_select_test_ctx)
		}
	}
	journal, reason := open_named_dir(s.root_fd, c.journal_name)
	if reason != .None {c.reason = reason; return true}
	defer close_fd(journal)
	has_journal, uncertain := entry_exists(journal, "journal")
	c.reason = prefix_publish_authority(s, w, !has_journal && !uncertain)
	if c.reason != .None {return true}
	// runstore pins and checks its own selected destination; here we check
	// the exact staged host occupants before each attempt to select it.
	if !host_dir_ok(s.root_fd, s.host_fd, c.host_name, s.device) ||
	   !prefix_file_unchanged(s.host_fd, "source", c.source_fd, s.device, w.source[:w.source_len], w.recheck[:w.source_len]) ||
	   !prefix_file_unchanged(s.host_fd, "binding", c.binding_fd, s.device, s.binding_bytes[:], c.raw[:]) ||
	   !prefix_file_unchanged(s.host_fd, LINEAGE_NAME, c.manifest_fd, s.device, w.manifest[:], c.manifest[:]) ||
	   !prefix_file_unchanged(s.host_fd, IDENTITY_NAME, c.identity_fd, s.device, w.prefix.id[:], c.identity[:]) {
		c.reason = .Bad_Result
		return true
	}
	has_journal, uncertain = entry_exists(journal, "journal")
	if has_journal || uncertain {
		c.reason = .Stale
	} else if st.owner_bound(&s.owner, s.token) != .None {
		c.reason = .Ownership_Lost
	} else if !prefix_live(s) {
		c.reason = .Cancelled
	}
	when RUNHOST_DRIVER {
		if c.checks == 3 && c.reason == .None {history_crash_cut("prefix_before_select")}
	}
	return c.reason != .None
}

// Reserve, stage and publish the child. Returns true only when the initial
// image is selected and the session holds the live head. Every other result
// has set the report, and an unknown commit has resolved from metadata only.
@(private)
publish_child :: proc(s: ^Session, w: ^Derive_Work, header: rs.Header, out: ^Report) -> bool {
	journal := id_hex(header.identity.run_id)
	host: [18]u8
	copy(host[:2], "h-")
	copy(host[2:], journal[:])
	if !publish_names_free(s.root_fd, string(host[:]), string(journal[:])) {
		set_store_error(out, .Stale, .Reserve)
		return false
	}
	// Guarded callers are asked once, after both names were seen free and
	// immediately before the first reservation. A refusal creates nothing.
	if !rerun_guard_admit(s) {
		report_error(out, "denied")
		return false
	}
	if w.prefix != nil {
		if reason := prefix_publish_authority(s, w, publish_names_free(s.root_fd, string(host[:]), string(journal[:]))); reason != .None {
			set_store_error(out, reason, .Validate)
			return false
		}
		if !publish_names_free(s.root_fd, string(host[:]), string(journal[:])) {
			set_store_error(out, .Stale, .Reserve)
			return false
		}
	}
	fd, reason := make_host_dir(s.root_fd, string(host[:]))
	if reason != .None {
		set_store_error(out, reason, .Reserve)
		return false
	}
	s.host_fd = fd
	s.result_ctx = {host_fd = fd, device = s.device, identity = s.identity}
	history_crash_cut("rerun_after_reserve")
	if reason = publish_stage(s, w); reason != .None {
		set_store_error(out, reason, .Stage)
		return false
	}
	history_crash_cut("rerun_after_stage")
	s.binding = {plan = s.plan, identity = s.identity}
	result: st.Commit_Result
	stamp: st.Stamp
	if w.prefix == nil {
		result, stamp = st.create_derived(&s.owner, s.token, header, s.binding, w.derived.seed, s.ws_a)
	} else {
		// lifetime: The synchronous Cancel_Check borrows the live session,
		// work, and pinned occupants until create_derived returns.
		fence := Prefix_Publish_Check{
			s = s, w = w, host_name = string(host[:]), journal_name = string(journal[:]), saved = context,
			source_fd = -1, binding_fd = -1, manifest_fd = -1, identity_fd = -1,
		}
		defer {
			for pin in ([4]i32{fence.source_fd, fence.binding_fd, fence.manifest_fd, fence.identity_fd}) {
				if pin >= 0 {close_fd(pin)}
			}
		}
		if reason = prefix_publish_pin(&fence); reason != .None {
			set_store_error(out, reason, .Stage)
			return false
		}
		result, stamp = st.create_derived(&s.owner, s.token, header, s.binding, w.derived.seed, s.ws_a, prefix_publish_cancel, &fence)
		if result.status.reason == .Cancelled && fence.reason != .None {result.status.reason = fence.reason}
	}
	// Driver only. The commit is real and its acknowledgement is lost.
	if result.status.reason == .None && rerun_fault("rerun_ack_lost") {
		result.status.reason = .Unknown_Commit
	}
	if result.status.reason == .Unknown_Commit {
		handle_unknown(s, st.Stamp{}, result)
		return false
	}
	if result.status.reason != .None {
		set_store_error(out, result.status.reason, result.status.phase)
		return false
	}
	s.stamp, s.head, s.scratch = stamp, s.ws_a, s.ws_b
	return true
}
