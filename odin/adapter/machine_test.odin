#+test
package adapter

// Tests of the pure machine: arithmetic against the Lean equations (T1 to T3,
// T8), the decision list over its whole finite domain (T4, T5), the close
// obligation and the absence of allocation.

import "core:mem"
import "core:testing"
import agent "../../vendor/miko/agent"

@(test)
test_budget_accept_boundaries :: proc(t: ^testing.T) {
	limits := [?]u64{0, 1, 10, max(u64) - 1, max(u64)}
	for limit in limits {
		used_values := [?]u64{0, limit / 2, limit - min(limit, 1), limit}
		for used in used_values {
			n_values := [?]u64{0, 1, limit - used, (limit - used) + 1, max(u64) - used, max(u64)}
			for n in n_values {
				new_used, ok := budget_accept(used, n, limit)
				fits := n <= limit - used // Lean: budget_ok_iff, used <= limit here
				testing.expect(t, ok == fits, "accept iff n <= limit - used")
				if ok {
					testing.expect(t, new_used == used + n && new_used <= limit, "accepted value is used + n and within the limit")
				} else {
					testing.expect(t, new_used == used, "a refusal leaves the counter unchanged")
				}
			}
		}
	}
	// used above cap is never accepted, whatever n is.
	_, over_ok := budget_accept(5, 0, 4)
	testing.expect(t, !over_ok, "used > cap is refused")
}

@(test)
test_budget_fold_stays_within_cap :: proc(t: ^testing.T) {
	// T2: the retained total is the sum of the accepted elements and never passes cap.
	sizes := [?]u64{3, 4, 0, 5, 1, 9, 2, 2, 100, 1}
	limit := u64(10)
	used := u64(0)
	accepted_sum := u64(0)
	for n in sizes {
		next, ok := budget_accept(used, n, limit)
		if ok {
			accepted_sum += n
		}
		used = next
		testing.expect(t, used <= limit, "fold stays within the limit")
	}
	testing.expect_value(t, used, accepted_sum)
}

@(test)
test_deadline_arithmetic :: proc(t: ^testing.T) {
	testing.expect_value(t, deadline_at(10, 5), u64(15))
	testing.expect_value(t, deadline_at(0, 0), u64(0))
	testing.expect_value(t, deadline_at(max(u64), 1), max(u64)) // saturates
	testing.expect_value(t, deadline_at(1, max(u64)), max(u64))
	testing.expect_value(t, deadline_at(max(u64) - 3, 3), max(u64))
	// T3: expired iff now - start >= budget, monotone in now.
	dl := deadline_at(100, 50)
	testing.expect(t, !deadline_expired(dl, 100), "not expired at start")
	testing.expect(t, !deadline_expired(dl, 149), "not expired one ms before")
	testing.expect(t, deadline_expired(dl, 150), "expired at start + budget")
	testing.expect(t, deadline_expired(dl, 151), "stays expired")
	testing.expect(t, deadline_expired(dl, max(u64)), "expired at the largest clock value")
}

@(test)
test_saturating_counters :: proc(t: ^testing.T) {
	testing.expect_value(t, sat_inc(0), u32(1))
	testing.expect_value(t, sat_inc(max(u32) - 1), max(u32))
	testing.expect_value(t, sat_inc(max(u32)), max(u32))

	// late_events saturates through the machine and never wraps.
	m := machine_init(10, 10)
	m.phase = .Prompting
	m.counts.prompts = 1
	m.counts.opens = 1
	m.held = true
	m.ever_held = true
	m.admitted = true
	m.cause = .Host_Cancel
	m.counts.late_events = max(u32) - 1
	_ = machine_event(&m, .TextDelta, 1)
	testing.expect_value(t, m.counts.late_events, max(u32))
	_ = machine_event(&m, .TextDelta, 1)
	testing.expect_value(t, m.counts.late_events, max(u32))
	m.counts.delivered = max(u32)
	machine_delivered(&m, true)
	testing.expect_value(t, m.counts.delivered, max(u32))
}

// --- decision list over the finite domain --------------------------------------------

// The independent oracle: the nine evidence bits stated from the design table.
all_evidence_holds :: proc(f: Facts) -> bool {
	if f.admission != .None || !f.opened || f.violation || f.cause != .None {
		return false
	}
	if !(f.prompt_ok && f.inner_err == .None) || !(f.close_ran && f.close_err == .None) {
		return false
	}
	if !(f.core_err == .None && f.attempts == 1) || f.stop != .Completed {
		return false
	}
	return f.result_utf8 && f.result_bytes <= f.result_cap
}

expected_for_kind :: proc(k: agent.Error_Kind) -> Reason {
	switch k {
	case .None:
		return .Contract_Violation
	case .UnsupportedProtocolVersion, .InvalidParams, .EnvNotProvided, .EnvConflict:
		return .Driver_Rejected
	case .UnsupportedCapability, .InterruptUnsupported:
		return .Capability_Blocked
	case .Process:
		return .Process_Failed
	case .Transport:
		return .Transport_Failed
	case .Cancelled:
		return .Driver_Cancelled
	case .Internal:
		return .Driver_Internal
	case .Protocol, .Codex:
		return .Protocol_Failed
	case .EmptyResponse:
		return .Empty_Response
	case .OutOfMemory:
		return .Out_Of_Memory
	case .CloseTimeout:
		return .Cleanup_Failed
	}
	return .Contract_Violation
}

expected_for_cause :: proc(c: Cause) -> Reason {
	switch c {
	case .None:
		return .Contract_Violation
	case .Host_Cancel:
		return .Cancelled
	case .Sink_Closed:
		return .Sink_Closed
	case .Deadline:
		return .Timed_Out
	case .Output_Limit, .Event_Limit:
		return .Output_Exceeded
	case .Permission_Denied:
		return .Permission_Denied
	}
	return .Contract_Violation
}

expected_for_stop :: proc(s: Stop_Class) -> Reason {
	switch s {
	case .Completed:
		return .None
	case .Truncated:
		return .Truncated
	case .Refused:
		return .Refused
	case .Tool:
		return .Tool_Stop
	case .Absent, .Unrecognized:
		return .Unverified
	}
	return .Unverified
}

// Checks T4 and the rows D1 to D10 of one fact set against the oracle.
facts_hold :: proc(f: Facts) -> bool {
	r := classify(f)
	// T4: completed exactly when every evidence bit holds.
	if (r == .None) != all_evidence_holds(f) {
		return false
	}
	// D1
	if f.admission != .None {
		return r == f.admission
	}
	// D2
	if f.violation {
		return r == .Contract_Violation
	}
	// D3
	if f.cause != .None {
		return r == expected_for_cause(f.cause)
	}
	// D4a (round 3, F6): a driver Cancelled over Miko's own OutOfMemory is the
	// local allocation failure.
	if f.inner_err == .Cancelled && f.core_err == .OutOfMemory {
		return r == .Out_Of_Memory
	}
	// D4
	if f.inner_err != .None {
		return r == expected_for_kind(f.inner_err)
	}
	// D5
	if f.core_err != .None {
		return r == expected_for_kind(f.core_err)
	}
	// D6
	if f.close_ran && f.close_err != .None {
		return r == .Cleanup_Failed
	}
	// D7
	if f.stop != .Completed {
		return r == expected_for_stop(f.stop)
	}
	// D8
	if f.result_bytes > f.result_cap {
		return r == .Output_Exceeded
	}
	if !f.result_utf8 {
		return r == .Invalid_Result
	}
	// D9 and D10
	if f.opened && f.prompt_ok && f.close_ran && f.attempts == 1 {
		return r == .None
	}
	return r == .Contract_Violation
}

// The admission reasons that checks 3 to 18 can produce.
ADMISSION_REASONS := [?]Reason {
	.Duplicate_Dispatch, .Authorization_Mismatch, .Unsupported_Route, .Permission_Required,
	.Permission_Escalation, .Tools_Unavailable, .Unsupported_Feature, .Environment_Not_Allowed,
	.Invalid_Driver, .Invalid_Identity, .Invalid_Prompt, .Invalid_Model, .Invalid_Executable,
	.Invalid_Working_Dir, .Invalid_Environment, .Invalid_Limits, .Cancelled,
}

@(test)
test_classify_exhaustive :: proc(t: ^testing.T) {
	// Result facts only matter through two comparisons, so four classes cover them:
	// fits, oversized, not UTF-8, and both.
	Result_Class :: struct {
		bytes, cap: u64,
		utf8:       bool,
	}
	classes := [?]Result_Class{{5, 10, true}, {11, 10, true}, {5, 10, false}, {11, 10, false}}
	// The error kind of a close only matters as zero or nonzero. Attempts only
	// matter as equal to one or not (0, 1, 2 and a large value).
	close_errors := [?]agent.Error_Kind{.None, .CloseTimeout, .Process}
	attempts_values := [?]u32{0, 1, 2, max(u32)}
	flags := [?]bool{false, true}

	checked := 0
	// Admission passed: the whole domain.
	for violation in flags {
		for cause in Cause {
			for inner in agent.Error_Kind {
				for core_err in agent.Error_Kind {
					for attempts in attempts_values {
						for opened in flags {
							for prompt_ok in flags {
								for close_ran in flags {
									for close_err in close_errors {
										for stop in Stop_Class {
											for rc in classes {
												f := Facts {
													admission    = .None,
													violation    = violation,
													cause        = cause,
													inner_err    = inner,
													core_err     = core_err,
													attempts     = attempts,
													opened       = opened,
													prompt_ok    = prompt_ok,
													close_ran    = close_ran,
													close_err    = close_err,
													stop         = stop,
													result_bytes = rc.bytes,
													result_cap   = rc.cap,
													result_utf8  = rc.utf8,
												}
												checked += 1
												if !facts_hold(f) {
													testing.expect(t, false, "decision list differs from the evidence oracle")
													return
												}
											}
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}
	// Admission refused: D1 decides before any other fact is read. The slice
	// varies every field that could interfere.
	for adm in ADMISSION_REASONS {
		for violation in flags {
			for cause in Cause {
				for inner in agent.Error_Kind {
					for stop in Stop_Class {
						for opened in flags {
							for close_ran in flags {
								f := Facts {
									admission   = adm,
									violation   = violation,
									cause       = cause,
									inner_err   = inner,
									attempts    = 1,
									opened      = opened,
									prompt_ok   = true,
									close_ran   = close_ran,
									stop        = stop,
									result_cap  = 10,
									result_utf8 = true,
								}
								checked += 1
								if !facts_hold(f) {
									testing.expect(t, false, "admission refusal is not decisive")
									return
								}
							}
						}
					}
				}
			}
		}
	}
	testing.expect(t, checked > 1_000_000, "the domain was enumerated")
}

// T5a (round 3): the D4a cell and its boundaries, over every wrapped and core kind
// after D1 to D3 have passed. Stated as properties, not as a copy of `classify`.
@(test)
test_classify_core_out_of_memory_rule :: proc(t: ^testing.T) {
	for inner in agent.Error_Kind {
		for core_err in agent.Error_Kind {
			f := Facts{inner_err = inner, core_err = core_err, attempts = 1, opened = true, prompt_ok = true, close_ran = true, stop = .Completed, result_utf8 = true}
			r := classify(f)
			switch {
			case inner == .Cancelled && core_err == .OutOfMemory:
				testing.expect_value(t, r, Reason.Out_Of_Memory)
				testing.expect_value(t, reason_category(r), Category.Internal)
			case inner == .Cancelled:
				// genuine driver cancellation, whatever else the core reported
				testing.expect_value(t, r, Reason.Driver_Cancelled)
			case inner != .None:
				// an unrelated driver fault keeps its own mapping
				testing.expect_value(t, r, expected_for_kind(inner))
			case core_err == .OutOfMemory:
				testing.expect_value(t, r, Reason.Out_Of_Memory) // D5
			}
		}
	}
	// A recorded cause, a violation or an admission refusal still wins.
	base := Facts{inner_err = .Cancelled, core_err = .OutOfMemory, attempts = 1, opened = true, prompt_ok = true, close_ran = true, stop = .Completed, result_utf8 = true}
	for cause in Cause {
		if cause == .None {
			continue
		}
		f := base
		f.cause = cause
		testing.expect_value(t, classify(f), expected_for_cause(cause))
	}
	v := base
	v.violation = true
	testing.expect_value(t, classify(v), Reason.Contract_Violation)
	a := base
	a.admission = .Unsupported_Route
	testing.expect_value(t, classify(a), Reason.Unsupported_Route)
}

@(test)
test_classify_rejects_non_admission_reason_in_d1 :: proc(t: ^testing.T) {
	// An admission field holding a non-admission reason is never read as success.
	f := Facts{admission = .Timed_Out, attempts = 1, opened = true, prompt_ok = true, close_ran = true, stop = .Completed, result_utf8 = true}
	testing.expect(t, classify(f) != .None, "a stray admission reason is not success")
	m := machine_init(10, 10)
	auth := Auth_State.Fresh
	testing.expect(t, !machine_admit(&m, &auth, .Timed_Out), "a non-admission preflight is refused")
	testing.expect_value(t, m.faults, u32(1))
	testing.expect_value(t, m.phase, Phase.Idle)
	testing.expect_value(t, auth, Auth_State.Fresh)
}

@(test)
test_stop_class_exact_bytes :: proc(t: ^testing.T) {
	testing.expect_value(t, classify_stop(""), Stop_Class.Absent)
	testing.expect_value(t, classify_stop("end_turn"), Stop_Class.Completed)
	testing.expect_value(t, classify_stop("stop_sequence"), Stop_Class.Completed)
	testing.expect_value(t, classify_stop("max_tokens"), Stop_Class.Truncated)
	testing.expect_value(t, classify_stop("refusal"), Stop_Class.Refused)
	testing.expect_value(t, classify_stop("tool_use"), Stop_Class.Tool)
	testing.expect_value(t, classify_stop("pause_turn"), Stop_Class.Tool)
	testing.expect_value(t, classify_stop("End_Turn"), Stop_Class.Unrecognized)
	testing.expect_value(t, classify_stop("end_turn "), Stop_Class.Unrecognized)
	testing.expect_value(t, classify_stop("unknown"), Stop_Class.Unrecognized)
}

@(test)
test_reason_tables_are_total :: proc(t: ^testing.T) {
	for r in Reason {
		testing.expect(t, len(reason_message(r)) > 0, "every reason has a message")
		if r == .None {
			testing.expect_value(t, reason_category(r), Category.None)
		} else {
			testing.expect(t, reason_category(r) != .None, "only None maps to category None")
		}
	}
	route, ok := parse_route("claude-code-agent")
	testing.expect(t, ok && route == .Claude_Code, "the one known route id")
	_, bad := parse_route("claude-code-agent ")
	testing.expect(t, !bad, "route ids match exactly")
	codex, other := parse_route("codex-agent")
	testing.expect(t, other && codex == .Codex, "Codex route is recognized")
	_, unknown := parse_route("unknown-agent")
	testing.expect(t, !unknown, "unknown routes are rejected")
}

// --- close obligation ---------------------------------------------------------------

admitted_machine :: proc(auth: ^Auth_State) -> Machine {
	m := machine_init(100, 5)
	_ = machine_admit(&m, auth, .None)
	return m
}

@(test)
test_close_obligation :: proc(t: ^testing.T) {
	auth := Auth_State.Fresh
	m := admitted_machine(&auth)
	testing.expect_value(t, auth, Auth_State.In_Flight)
	testing.expect(t, machine_open_start(&m), "open")
	testing.expect_value(t, m.phase, Phase.Opening)
	testing.expect(t, !m.held, "Opening holds no handle")
	machine_open_done(&m, .None)
	testing.expect(t, m.held && m.opened, "Ready holds the handle")
	testing.expect(t, machine_prompt_start(&m), "prompt")
	machine_prompt_done(&m, .None, false)
	testing.expect_value(t, m.phase, Phase.Prompted)
	testing.expect(t, machine_close_start(&m), "close start")
	testing.expect_value(t, m.phase, Phase.Closing)
	testing.expect(t, m.held, "Closing still holds the handle")
	testing.expect_value(t, m.counts.closes, u32(0))
	testing.expect(t, machine_safe(&m), "invariant in Closing")
	machine_close_done(&m, .Process) // a failed close still releases the handle
	testing.expect(t, !m.held, "close done releases")
	testing.expect_value(t, m.counts.closes, u32(1))
	testing.expect(t, !machine_close_start(&m), "a second close is refused")
	testing.expect_value(t, m.counts.closes, u32(1))
	testing.expect_value(t, m.faults, u32(1))
	reason := machine_finish(&m, &auth, Core_Report{err_kind = .None, attempts = 1, stop = .Completed, result_bytes = 1, result_cap = 2, result_utf8 = true})
	testing.expect_value(t, reason, Reason.Contract_Violation) // a fault clears No_Violation
	testing.expect_value(t, m.phase, Phase.Done)
	testing.expect_value(t, auth, Auth_State.Spent)
	testing.expect(t, machine_safe(&m), "invariant in Done")
}

@(test)
test_machine_refuses_illegal_calls_without_effect :: proc(t: ^testing.T) {
	auth := Auth_State.Fresh
	m := machine_init(100, 5)
	// Nothing is legal before admission except admit.
	testing.expect(t, !machine_open_start(&m), "open before admit")
	testing.expect(t, !machine_prompt_start(&m), "prompt before admit")
	testing.expect(t, !machine_close_start(&m), "close before admit")
	machine_open_done(&m, .None)
	machine_prompt_done(&m, .None, false)
	machine_close_done(&m, .None)
	testing.expect_value(t, m.faults, u32(6))
	testing.expect_value(t, m.phase, Phase.Idle)
	testing.expect_value(t, m.counts, Counts{})
	// finish before admission is refused and spends nothing.
	reason := machine_finish(&m, &auth, Core_Report{})
	testing.expect(t, reason != .None, "finish before admit is never success")
	testing.expect_value(t, auth, Auth_State.Fresh)
	testing.expect_value(t, m.phase, Phase.Idle)
	// Cancellation has no effect in Idle or Done.
	machine_cancel(&m, .Host_Cancel)
	testing.expect_value(t, m.cause, Cause.None)
}

@(test)
test_cause_latches_and_stops_dispatch :: proc(t: ^testing.T) {
	auth := Auth_State.Fresh
	m := admitted_machine(&auth)
	machine_cancel(&m, .Deadline)
	machine_cancel(&m, .Host_Cancel)
	testing.expect_value(t, m.cause, Cause.Deadline) // first cause wins
	testing.expect(t, machine_stopping(&m), "stopping once a cause is recorded")
	testing.expect(t, !machine_open_start(&m), "no open after a cause")
	testing.expect_value(t, m.counts.opens, u32(0))
	testing.expect_value(t, m.faults, u32(0)) // a refusal after a cause is not a violation
	testing.expect_value(t, m.phase, Phase.Closed)
	reason := machine_finish(&m, &auth, Core_Report{})
	testing.expect_value(t, reason, Reason.Timed_Out)
	testing.expect_value(t, m.counts.closes, u32(0))
}

@(test)
test_deadline_window_closes_with_the_prompt :: proc(t: ^testing.T) {
	auth := Auth_State.Fresh
	m := admitted_machine(&auth)
	_ = machine_open_start(&m)
	machine_open_done(&m, .None)
	_ = machine_prompt_start(&m)
	testing.expect(t, machine_deadline_live(&m), "live while prompting")
	machine_prompt_done(&m, .None, true) // success is never failed by the deadline
	testing.expect_value(t, m.cause, Cause.None)
	testing.expect(t, !machine_deadline_live(&m), "closed after the prompt returned")
	machine_clock(&m, true)
	testing.expect_value(t, m.cause, Cause.None)

	auth2 := Auth_State.Fresh
	m2 := admitted_machine(&auth2)
	_ = machine_open_start(&m2)
	machine_open_done(&m2, .None)
	_ = machine_prompt_start(&m2)
	machine_prompt_done(&m2, .Process, true) // a failed prompt past the deadline is a timeout
	testing.expect_value(t, m2.cause, Cause.Deadline)
}

@(test)
test_event_budgets :: proc(t: ^testing.T) {
	auth := Auth_State.Fresh
	m := machine_init(10, 2)
	_ = machine_admit(&m, &auth, .None)
	_ = machine_open_start(&m)
	machine_open_done(&m, .None)
	_ = machine_prompt_start(&m)
	testing.expect(t, machine_event(&m, .TextDelta, 10), "exactly the byte cap")
	testing.expect_value(t, m.counts.stream_bytes, u64(10))
	testing.expect(t, machine_event(&m, .Usage, 0), "a zero byte event still counts as an event")
	testing.expect(t, !machine_event(&m, .TextDelta, 0), "event cap + 1")
	testing.expect_value(t, m.cause, Cause.Event_Limit)
	testing.expect_value(t, m.counts.events, u32(2))

	auth2 := Auth_State.Fresh
	m2 := machine_init(10, 5)
	_ = machine_admit(&m2, &auth2, .None)
	_ = machine_open_start(&m2)
	machine_open_done(&m2, .None)
	_ = machine_prompt_start(&m2)
	testing.expect(t, !machine_event(&m2, .TextDelta, 11), "byte cap + 1")
	testing.expect_value(t, m2.cause, Cause.Output_Limit)
	testing.expect_value(t, m2.counts.stream_bytes, u64(0))
}

// --- no allocation ---------------------------------------------------------------------

machine_run_without_allocator :: proc() -> bool {
	context.allocator = mem.panic_allocator()
	context.temp_allocator = mem.panic_allocator()
	auth := Auth_State.Fresh
	m := machine_init(100, 5)
	_ = machine_admit(&m, &auth, .None)
	_ = machine_open_start(&m)
	machine_open_done(&m, .None)
	_ = machine_prompt_start(&m)
	_ = machine_event(&m, .TextDelta, 5)
	machine_delivered(&m, true)
	machine_prompt_done(&m, .None, false)
	_ = machine_close_start(&m)
	machine_close_done(&m, .None)
	f := Facts{opened = true}
	_ = classify(f)
	_ = machine_finish(&m, &auth, Core_Report{err_kind = .None, attempts = 1, stop = .Completed, result_bytes = 5, result_cap = 8, result_utf8 = true})
	return machine_safe(&m) && m.reason == .None
}

@(test)
test_machine_procedures_do_not_allocate :: proc(t: ^testing.T) {
	testing.expect(t, machine_run_without_allocator(), "machine ran to success under a panicking allocator")
}
