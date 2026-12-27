#+build darwin
package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import tc "../../../odin/taskcommand"

Custody_Replay :: struct {
	host: tc.Run_Custody,
	allowed: bool,
	starts, messages, reports: int,
	version, fence: i64,
	lease: tc.Lease_Facts,
	report: tc.Report_Disposition,
}

replay_custody :: proc(input: string) -> bool {
	w := Custody_Replay{
		version = 2, fence = 1,
		lease = {active = true, fence_matches = true, digest_matches = true, unexpired = true},
	}
	successor := Successor_Replay{phase = "scheduled", version = 4, fence = 2}
	rest := input
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.fields(line)
		defer delete(fields)
		if len(fields) != 4 {return false}
		slot, slotted := strconv.parse_int(fields[1], 10)
		id, numbered := strconv.parse_u64(fields[2], 10)
		if !slotted || !numbered || slot < 0 || slot > 1 {return false}
		t := tc.Custody_Ticket{slot, id}
		flag := fields[3] == "1"
		if !flag && fields[3] != "0" {return false}
		w.allowed = false
		switch fields[0] {
		case "init":
		case "reserve": _, w.allowed = tc.custody_reserve(&w.host)
		case "close": tc.custody_close(&w.host); w.allowed = true
		case "commit": w.allowed = tc.custody_finish_admission(&w.host, t, .Committed)
		case "rollback": w.allowed = tc.custody_finish_admission(&w.host, t, .Rolled_Back)
		case "unknown": w.allowed = tc.custody_finish_admission(&w.host, t, .Unknown)
		case "deliver":
			w.allowed = tc.custody_deliver(&w.host, t)
			if w.allowed {w.starts += 1}
		case "finish": w.allowed = tc.custody_finish_execution(&w.host, t, flag)
		case "join": w.allowed = tc.custody_drained(&w.host)
		case "suspend":
			if w.report == .Unknown {w.report = .Pending}
		case "expire": w.lease.unexpired = false
		case "cancel": w.lease.cancel_pending = true
		case "stale": w.lease.fence_matches = false
		case "fresh": w.lease.unexpired, w.lease.cancel_pending, w.lease.fence_matches = true, false, true
		case "recover":
			result := tc.custody_report({
				disposition = w.report, authenticated = flag, exact_binding = w.lease.fence_matches,
				published_matches = true, live = w.lease, version = w.version, fence = w.fence,
			})
			w.allowed = result.action != .Refuse
			w.version, w.fence = result.version, result.fence
			if result.action == .Publish {
				w.report = .Reported
				w.reports += 1
				w.messages += 1
			}
		case "orphan":
			registration := tc.Run_Registration.Stopped if flag else .Delivered
			observation := tc.Process_Observation.Indeterminate
			if id <= u64(tc.Process_Observation.Absent) {observation = tc.Process_Observation(id)}
			w.allowed = tc.custody_may_fence({
				registration = registration, mode = .Foreground if slot == 0 else .Composed,
				process = observation, exact_binding = w.lease.fence_matches, strictly_expired = !w.lease.unexpired,
				verified_root = true, in_process_tree = true, committed_prefix = true,
			})
		case: if !strings.has_prefix(fields[0], "succ-") {return false}
		}
		replay_successor_step(&successor, fields[0], t, flag)
		a, b := w.host.slots[0], w.host.slots[1]
		fmt.println(a.phase, a.ticket, b.phase, b.ticket, w.host.last_ticket, int(w.host.closed), int(w.allowed),
			w.starts, w.messages, w.reports, w.version, w.fence, int(!w.lease.unexpired),
			int(w.lease.cancel_pending), int(w.lease.fence_matches), w.report, "|",
			successor.permits[0], successor.permits[1], successor.winner, successor.phase, int(successor.closed),
			int(successor.spent), int(successor.claim), int(successor.expired), successor.entries,
			successor.accepted, successor.sends, successor.version, successor.fence, int(successor.allowed))
	}
	return true
}

Successor_Replay :: struct {
	permits: [2]u64,
	winner: u64,
	phase: string,
	closed, spent, claim, expired, allowed: bool,
	entries, accepted, sends: int,
	version, fence: i64,
}

replay_successor_step :: proc(s: ^Successor_Replay, op: string, ticket: tc.Custody_Ticket, flag: bool) {
	s.allowed = false
	matching := ticket.id > 0 && ticket.id == s.permits[ticket.slot]
	live := tc.Lease_Facts{
		active = s.claim, fence_matches = ticket.id == s.winner, digest_matches = true, unexpired = !s.expired,
	}
	switch op {
	case "succ-approve":
		if !s.closed && ticket.id > 0 && s.phase != "settled" &&
		   tc.successor_may_reissue(s.spent, s.phase == "uncertain") &&
		   tc.successor_explicit_approval(flag, true) {
			s.permits[ticket.slot] = ticket.id
			s.allowed = true
		}
	case "succ-close":
		s.closed, s.allowed, s.permits = true, true, {}
	case "succ-rollback":
		if matching {
			s.permits[ticket.slot] = 0
			s.allowed = true
		}
	case "succ-commit", "succ-unknown":
		if s.closed {return}
		v := tc.decide_successor({
			scheduled = true, consistent = true, predecessor_verified = true, answer_verified = true,
			host_matches = tc.successor_host_matches("pin", "pin" if flag || op == "succ-unknown" else "other"),
			source_unspent = !s.spent, nonce_unspent = true, grant_verified = matching,
			dependencies_met = true, local_placement = true, guard_supported = true,
			version = 4, expected_version = 4, fence = 2, expected_fence = 2, prefix_visits = 2, suffix_visits = 1,
		})
		if v.refusal == .None {
			s.allowed, s.spent, s.claim, s.winner = true, true, true, ticket.id
			s.phase, s.version, s.fence = "queued", v.version, v.fence
			if op == "succ-unknown" {s.phase, s.permits = "uncertain", {}}
		}
	case "succ-deliver", "succ-renew", "succ-lose":
		if s.phase == "queued" && tc.lease_live(live) {
			s.allowed = true
			if op == "succ-deliver" {s.phase = "delivered"}
			if op == "succ-lose" {s.phase = "uncertain"}
		}
	case "succ-enter":
		if s.phase == "delivered" && s.entries == 0 && tc.lease_live(live) &&
		   tc.successor_entry_allowed("next", "next" if flag else "prefix", true) {
			s.entries, s.allowed = 1, true
		}
	case "succ-publish":
		v := tc.settle({
			running = s.phase == "delivered" && s.entries == 1, lease = live, status = .Completed,
			completion_clear = true, version = s.version, fence = s.fence,
		})
		if v.refusal == .None {
			s.phase, s.claim, s.allowed = "settled", false, true
			s.version, s.fence, s.accepted, s.sends = v.version, v.fence, 1, 1
		}
	case "succ-expire":
		s.expired = true
	case "succ-reopen":
		s.permits, s.closed, s.expired, s.allowed = {}, false, false, true
		if s.claim {s.phase = "uncertain"}
	}
}
