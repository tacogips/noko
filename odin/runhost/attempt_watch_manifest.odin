package runhost

import rc "../recovery"
import rp "../runprogress"
import st "../runstore"

#assert(st.WATCH_PROMPT_LIMIT == rp.WATCH_MAX_PROMPT_BYTES)
#assert(st.MONITOR_MAX_REPLACEMENTS == rc.MAX_CAP)

// On reopen the host supplies the selected manifest and bytes read from the
// separate private input. The policy digest covers the complete engine policy.
@(private)
watch_restore_policy :: proc(m: st.Watch_Manifest, prompt: string) -> (rc.Policy, bool) {
	if len(prompt) != int(m.prompt.size) || !rp.watch_prompt_valid(prompt) ||
	   sha256(transmute([]u8)prompt) != m.prompt.hash {
		return {}, false
	}
	if m.strategy != .Nudge && m.strategy != .Rerun {return {}, false}
	strategy: rc.Strategy
	switch m.strategy {
	case .Nudge: strategy = .Nudge
	case .Rerun: strategy = .Rerun
	}
	policy := rc.Policy{
		enabled = true, strategy = strategy,
		check_ms = m.check_ms, stall_ms = m.stall_ms, grace_ms = m.grace_ms,
		max_nudges = m.max_nudges, max_replacements = m.max_replacements,
		final_limit = m.final_limit,
	}
	if !rc.policy_valid(policy) || policy.stall_ms >= m.deadline_ms || rc.policy_digest(policy) != m.policy {
		return {}, false
	}
	return policy, true
}
