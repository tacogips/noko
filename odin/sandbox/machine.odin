package sandbox

// When to signal, reap and report: a pure step over facts that the loop of
// run_darwin.odin collects. machine.qnt models the same table.

Phase :: enum u8 {
	Running,
	Stopping,
	Killing,
	Confirming,
	Draining,
	Done,
	Lost,
}

Cause :: enum u8 {
	None,
	Exited,
	Timeout,
	Cancelled,
}

Act :: enum u8 {
	Wait,
	Term_Group,
	Kill_Group,
	Reap,
}

// Zero is Live, the careful answer.
Group :: enum u8 {
	Live,
	Ending,
	Gone,
}

Machine :: struct {
	phase: Phase,
	cause: Cause,
}

Facts :: struct {
	group:      Group,
	exited:     bool,
	cancel:     bool,
	deadline:   bool,
	grace_over: bool,
	kill_over:  bool,
	drained:    bool,
	drain_over: bool,
}

// The cause is set once, when Running is left, and never changes. No act after
// Reap signals the group.
step :: proc "contextless" (m: Machine, f: Facts) -> (Machine, Act) {
	switch m.phase {
	case .Running:
		if f.exited {return {.Killing, .Exited}, .Kill_Group}
		if f.cancel {return {.Stopping, .Cancelled}, .Term_Group}
		if f.deadline {return {.Stopping, .Timeout}, .Term_Group}
	case .Stopping:
		if (f.exited && f.group != .Live) || f.grace_over {return {.Killing, m.cause}, .Kill_Group}
	case .Killing:
		ended := f.exited && f.group != .Live
		when MUTANT == "reap_early" {
			ended = f.exited
		}
		if ended {return {.Confirming, m.cause}, .Reap}
		if f.kill_over {return {.Lost, m.cause}, .Wait}
		return m, .Kill_Group
	case .Confirming:
		// Only ESRCH proves that the group is gone.
		gone := f.group == .Gone
		when MUTANT == "confirm_early" {
			gone = f.group != .Live
		}
		if gone {return {.Draining, m.cause}, .Wait}
		if f.kill_over {return {.Lost, m.cause}, .Wait}
	case .Draining:
		if f.drained || f.drain_over {return {.Done, m.cause}, .Wait}
	case .Done, .Lost:
	}
	return m, .Wait
}
