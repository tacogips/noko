package main

import "core:fmt"
import "core:os"
import policy "../.."

// Construct production inputs independently of the Lean evaluator.
// Nonzero unused fields distinguish normalization from a shallow copy.
snapshot :: proc(status: policy.Subscription_Status, credits, sample: int) -> (s: policy.Subscription_Snapshot) {
	s.vendor = .Codex
	s.source = .OAuth
	s.captured_s = 100
	s.status = status
	s.has_credits = credits != 0
	s.credits = {unit = .USD, used = 123, limit = 42, balance = 17, unlimited = true}
	if credits >= 2 {
		s.credits.present = {.Used}
		s.credits.used = -1 if credits == 3 else 0
	}
	if sample == 0 { return }
	s.window_count = 1
	s.windows[0] = {.Five_Hour, 18000, 2500, false, true, 110}
	if sample >= 5 && sample <= 7 {
		s.window_count = 2
		s.windows[1] = {.Weekly, 604800, 4000, false, false, 999}
	}
	switch sample {
	case 2, 6: s.windows[0].hit = true
	case 3: s.windows[0].utilization_bps = 10000
	case 4: s.windows[0].utilization_bps = 0
	case 7: s.windows[1].utilization_bps = 10000
	case 8: s.windows[0].duration_s = 1
	}
	return
}

retained :: proc(s: policy.Subscription_Snapshot, a: policy.Assessment, now: u64, sample: int) -> (active, elapsed: int, ok: bool) {
	// Only fresh, valid observations retain the original windows, even
	// when every reset has elapsed and the resulting status is Expired.
	fresh := now >= 100 && now < 120 && sample != 8 &&
		(s.status == .Available || s.status == .Limit_Hit) &&
		(!s.has_credits || s.credits.used >= 0)
	expected: policy.Credits
	if fresh && s.has_credits {
		expected = {unit = .USD, present = s.credits.present}
	}
	if a.credits != expected || a.has_credits != (fresh && s.has_credits) { return }
	if a.window_count != (s.window_count if fresh else 0) { return }
	for actual, i in a.windows {
		w: policy.Usage_Window
		if i < int(a.window_count) {
			w = s.windows[i]
			if !w.has_reset { w.reset_s = 0 }
			if w.has_reset && w.reset_s <= now { elapsed += 1 } else { active += 1 }
		}
		if actual != w || a.expired[i] != (w.has_reset && w.reset_s <= now) { return }
	}
	ok = true
	return
}

main :: proc() {
	statuses := [?]policy.Subscription_Status{.Available, .Limit_Hit, .Unauthorized, .Token_Expired, .Unavailable, .Stale}
	times := [?]u64{99,109,110,119,120}
	for status, k in statuses {
		for credits in 0..<4 {
			for sample in 0..<9 {
				for now in times {
					s := snapshot(status, credits, sample)
					before := s
					a := policy.assess(.Codex, .OAuth, &s, now, 20)
					active, elapsed, ok := retained(before, a, now, sample)
					if !ok || s != before {
						fmt.eprintln("retained field mismatch", k, credits, sample, now, a)
						os.exit(1)
					}
					fmt.println(k, credits, sample, now, a.status, a.has_remaining,
						a.remaining_bps, a.has_credits, active, elapsed)
				}
			}
		}
	}
	settlements()
}

settle :: proc(route: policy.Route, k: int, oom, output, usage: bool) -> bool {
	g: policy.Grant
	s: policy.Lifecycle
	t := policy.Ticket{route.request.attempt, 42}
	if policy.grant_issue(&g, route, t.serial) != .Ok ||
	   policy.grant_begin(&g, &s, route, t.serial) != .Ok ||
	   !policy.lifecycle_dispatch(&s, t) { return false }
	f := policy.Finish_Facts{attempts=1, returned=true, stop_class=.End_Turn, output_valid=output,
		usage_valid=usage, usage_present=true, result_out_of_memory=oom}
	switch k {
	case 1:
		if !policy.lifecycle_stop(&s,t,.Cancelled) { return false }
		f.final_stop = .Timeout
	case 2: f.final_stop = .Timeout
	case 3: f.attempts = 0
	case 4: f.attempts = 2
	case 5: f.primary = .OutOfMemory
	case 6: f.primary = .Cancelled
	case 7: f.primary = .EmptyResponse
	case 8: f.primary = .Protocol
	case 9: f.primary = .Process
	case 10: f.primary = .Transport
	case 11: f.primary = .Internal
	case 12: f.close = .CloseTimeout
	case 13: f.stop_class = .Max_Tokens
	case 14: f.stop_class = .Refusal
	case 15: f.stop_class = .Tool_Use
	case 16: f.stop_class = .Unknown
	case 17: f.unknown_outcome = true
	case 18: f.usage_present = false
	case 19: f.returned = false
	}
	done := policy.grant_finish(&g, &s, t, f)
	if done != f.returned || !s.charged { return false }
	if done {
		if s.phase != .Done || s.owner_grant != nil || s.owner_control != nil ||
		   s.primary != f.primary || s.close != f.close { return false }
	} else if s.phase != .Running || g.state != .Held { return false }
	before, grant := s, g
	if policy.grant_finish(&g, &s, t, f) || s != before || g != grant { return false }
	name := fmt.tprintf("%v", s.verdict)
	if s.cause != .None { name = fmt.tprintf("%v.%v", s.verdict, s.cause) }
	fmt.println("finish", k, oom, output, usage, name, g.state == .Spent,
		s.published, s.usage_committed, s.cleanup_failed, s.unresolved)
	return true
}

settlements :: proc() {
	caps := policy.Limits{300000, 1048576, 65536, 4096}
	r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
	l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
	w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
	p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
	route, reason := policy.resolve(r, p, l, w, caps)
	if reason != .None { os.exit(1) }
	flags := [?]bool{false,true}
	for oom in flags {
		for output in flags {
			for usage in flags {
				for k in 0..<20 {
					if !settle(route,k,oom,output,usage) {
						fmt.eprintln("settlement mismatch",k,oom,output,usage)
						os.exit(1)
					}
				}
			}
		}
	}
}
