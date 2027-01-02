// Pure selection of committed blocking findings
// (docs/migration/noko-loop-gate-finding-projection.md). The whole run is
// bound to its rejected gates before any filter. The Lean proof and the Quint
// model beside this package state the same rules. The gate applies its mutants
// to private copies of this file, so keep the marked lines exact.
package loopbaseline

import rp "../reviewpersist"

// Accept is a gate without blocking findings. Any selects every gate.
Gate_Filter :: enum u8 {Any, Review, Accept}

// An Invalid severity selects every severity.
Finding_Filter :: struct {
	gate:     Gate_Filter,
	severity: rp.Severity,
}

// The validated set of one rejected review, named by its closed ticket.
Finding_Group :: struct {
	step, execution: u32,
	rows:            []rp.Finding,
}

// Position of one selected row.
Finding_Ref :: struct {
	group, row: u16,
}

Finding_Reason :: enum u8 {
	None,
	Invalid_Input,
	Missing_Set,
	Misbound_Set,
	Invalid_Set,
	Extra_Set,
	Not_Confirmed,
}

// Groups match the rejected gates one to one in order. On success out holds the
// stable filter of the concatenated sets. Any other reason selects nothing.
select_findings :: proc(
	evidence: ^Evidence, groups: []Finding_Group, filter: Finding_Filter, out: []Finding_Ref,
) -> (n: int, reason: Finding_Reason) {
	if !evidence_valid(evidence) || u8(filter.gate) > u8(Gate_Filter.Accept) || u8(filter.severity) > u8(rp.Severity.Critical) {
		return 0, .Invalid_Input
	}
	next, total := 0, 0
	for gate in evidence.gates[:evidence.n_gates] {
		if gate.decision != .Rejected { continue }
		if next >= len(groups) { return 0, .Missing_Set } // missing
		group := groups[next]
		if group.step != gate.step || group.execution != gate.execution { return 0, .Misbound_Set } // binding
		if len(group.rows) < 1 || len(group.rows) > rp.MAX_FINDINGS { return 0, .Invalid_Set } // nonempty
		for row in group.rows {
			if row.severity == .Invalid || u8(row.severity) > u8(rp.Severity.Critical) { return 0, .Invalid_Set }
		}
		total += len(group.rows)
		next += 1
	}
	if next != len(groups) { return 0, .Extra_Set } // extra
	if len(out) < total { return 0, .Invalid_Input }
	if filter.gate == .Accept { return 0, .None } // accept
	for group, i in groups {
		for row, j in group.rows {
			if filter.severity != .Invalid && row.severity != filter.severity { continue } // severity
			out[n] = {u16(i), u16(j)}
			n += 1
		}
	}
	return n, .None
}

// A selection is published only after the final evidence and ownership fence.
publish_findings :: proc "contextless" (reason: Finding_Reason, confirmed: bool) -> Finding_Reason {
	if reason != .None { return reason }
	if !confirmed { return .Not_Confirmed } // fence
	return .None
}
