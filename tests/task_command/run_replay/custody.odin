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
		case: return false
		}
		a, b := w.host.slots[0], w.host.slots[1]
		fmt.println(a.phase, a.ticket, b.phase, b.ticket, w.host.last_ticket, int(w.host.closed), int(w.allowed),
			w.starts, w.messages, w.reports, w.version, w.fence, int(!w.lease.unexpired),
			int(w.lease.cancel_pending), int(w.lease.fence_matches), w.report)
	}
	return true
}
