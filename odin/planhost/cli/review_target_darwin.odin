#+build darwin
package cli

// Strict framing of typed review replies. The first line echoes the answering
// gate exactly once. A rejection lists 1 to 64 lines
//   finding TARGET RULE LOCATION SEVERITY DEFECT
// with single spaces and one agreed TARGET. Other verdicts carry no findings.
// Ordinary prose is ignored and never selects a route. A second protocol line
// or a malformed finding rejects the whole reply. Field bounds are checked by
// canonical_set before any byte is staged.

import "core:strings"
import rp "../../reviewpersist"
import rhost "../../runhost"

// Strings borrow the reply, which the caller keeps through canonicalization.
review_target_reply :: proc(reply: []u8, gate: rp.Target, rejected: bool, dst: []rp.Finding) -> (n: int, destination: rp.Target, ok: bool) {
	if !rp.target_valid(gate) {return}
	rest := string(reply)
	first, has_first := strings.split_iterator(&rest, "\n")
	if !has_first || !strings.has_prefix(first, rhost.REVIEW_TARGET_TAG) ||
	   first[len(rhost.REVIEW_TARGET_TAG):] != rp.target_name(gate) {return}
	for line in strings.split_iterator(&rest, "\n") {
		if strings.has_prefix(line, "noko-") {return}
		if !strings.has_prefix(line, "finding ") {continue}
		if !rejected || n == len(dst) {return}
		fields := line[len("finding "):]
		tag, tag_ok := trusted_word(&fields)
		rule, rule_ok := trusted_word(&fields)
		location, location_ok := trusted_word(&fields)
		level, level_ok := trusted_word(&fields)
		if !tag_ok || !rule_ok || !location_ok || !level_ok || len(fields) == 0 {return}
		target, known := rp.target_parse(tag)
		if !known || (n > 0 && target != destination) {return}
		destination = target
		severity := rp.Severity.Invalid
		switch level {
		case "low": severity = .Low
		case "medium": severity = .Medium
		case "high": severity = .High
		case "critical": severity = .Critical
		case: return
		}
		dst[n] = rp.Finding{rule = rule, location = location, severity = severity, defect = fields}
		n += 1
	}
	ok = !rejected || n > 0
	return
}

@(private)
review_trusted_targeted :: proc(ctx: rawptr, reply: []u8, gate: rp.Target, rejected: bool, dst: []rp.Finding) -> (n: int, destination: rp.Target, ok: bool) {
	if ctx == nil {return}
	return review_target_reply(reply, gate, rejected, dst)
}
