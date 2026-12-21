// Package runprogress is the pure R3-F1 seam between the runhost coordinator
// and the production recovery engine. It owns no clock, queue, worker, store
// or provider. It imports recovery, runstate and flowrun only. Runhost and
// replay share its admission and authorization predicates.
package runprogress

import fr "../flowrun"
import rc "../recovery"

Pair_Status :: enum u8 {Ok, Bad_Stall, Bad_Replacements, Policy, Budget}

// Canonical unsigned decimal, no sign, no leading zero, no overflow.
parse_decimal :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {return 0, false}
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

// Resolve the opt-in pair into a recovery policy. S is positive and N runs
// from zero through recovery.MAX_CAP. The check interval is min(S, 30) seconds
// and every other field keeps its D18 default. The stall window must fit in
// the root deadline.
request_policy :: proc(stall_s, replacements: u64, deadline_ms: u64) -> (rc.Policy, Pair_Status) {
	if stall_s == 0 {return {}, .Bad_Stall}
	if replacements > rc.MAX_CAP {return {}, .Bad_Replacements}
	layers: [4]rc.Layer
	layers[0] = rc.Layer{
		monitoring = .Enabled,
		check_s = {true, min(stall_s, rc.DEFAULT_CHECK_S)},
		stall_s = {true, stall_s},
		max_replacements = {true, replacements},
	}
	p, st := rc.resolve_policy(layers)
	if st != .Ok || !rc.policy_valid(p) {return {}, .Policy}
	if p.stall_ms >= deadline_ms || deadline_ms > fr.MAX_DEADLINE_MS {return {}, .Budget}
	return p, .Ok
}

// Parse both option values and resolve them.
request_policy_text :: proc(stall_text, repl_text: string, deadline_ms: u64) -> (rc.Policy, Pair_Status) {
	s, ok1 := parse_decimal(stall_text)
	if !ok1 {return {}, .Bad_Stall}
	n, ok2 := parse_decimal(repl_text)
	if !ok2 {return {}, .Bad_Replacements}
	return request_policy(s, n, deadline_ms)
}
