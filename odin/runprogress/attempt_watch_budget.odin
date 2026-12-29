package runprogress

import fr "../flowrun"
import rc "../recovery"

// One selected run-wide ledger, including every logical scheduler issue.
// A takeover of an unclaimed reservation reuses its selected debit, so it
// does not call this decision. There is no credit operation.
Watch_Budget :: struct {
	limit, replacement_cap: u32,
	issued, nudges, replacements: u32,
}

Watch_Debit :: enum u8 {None, Issue, Nudge, Rerun, Handover}
Watch_Budget_Result :: enum u8 {Invalid, Applied, Root_Limit, Restart_Cap}

// This decision checks accounting only. It creates no volatile permission:
// the coordinator still has to select the proposal with its evidence record.
watch_debit :: proc(current: Watch_Budget, kind: Watch_Debit, count: u32) -> (Watch_Budget, Watch_Budget_Result) {
	if current.limit == 0 || current.limit > fr.MAX_BUDGET ||
	   current.replacement_cap > rc.MAX_CAP || current.replacements > current.replacement_cap ||
	   count == 0 || count > fr.MAX_CONCURRENCY || (kind != .Issue && count != 1) ||
	   kind == .None || u8(kind) > u8(Watch_Debit.Handover) {
		return current, .Invalid
	}
	used := u64(current.issued) + u64(current.nudges) + u64(current.replacements)
	if used > u64(current.limit) {return current, .Invalid}
	replacement := kind == .Rerun || kind == .Handover
	if replacement && current.replacements == current.replacement_cap {return current, .Restart_Cap}
	if u64(count) > u64(current.limit) - used {return current, .Root_Limit}
	next := current
	switch kind {
	case .None: return current, .Invalid
	case .Issue: next.issued += count
	case .Nudge: next.nudges += 1
	case .Rerun, .Handover: next.replacements += 1
	}
	return next, .Applied
}
