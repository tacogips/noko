package appdecide

// One confirmation, one cancel (invariant I5).

Confirm_Phase :: enum u8 {
	Idle,
	Armed, // the prompt is asked for but not yet on screen
	Ready, // a drawn frame showed the prompt
	Sent, // the cancel was sent and its outcome is not yet known
}

Confirm :: struct {
	phase:       Confirm_Phase,
	run, ticket: u64,
}

Confirm_Event_Kind :: enum u8 {
	Arm, // run, live: the person pressed Cancel run
	Shown, // run: a drawn frame contained the prompt of this run
	Confirm, // live
	Back, // Keep running, Escape, another selection, window hidden
	Data, // live: new data
	Posted, // ticket: the hub accepted
	Refused, // the hub had no room
	Outcome, // ticket
}

// live means: the latest data shows the run of the prompt (for Arm: run) as
// Running, Waiting or Nonterminal.
Confirm_Event :: struct {
	kind:        Confirm_Event_Kind,
	run, ticket: u64,
	live:        bool,
}

// send is true exactly once per confirmation.
confirm_step :: proc "contextless" (c: Confirm, e: Confirm_Event) -> (next: Confirm, send: bool) {
	next = c
	armed := c.phase == .Armed || c.phase == .Ready
	switch e.kind {
	case .Arm:
		if e.live && e.run != 0 && c.phase != .Sent {
			next = {phase = .Armed, run = e.run}
		}
	case .Shown:
		if c.phase == .Armed && e.run == c.run {next.phase = .Ready}
	case .Confirm:
		ready := c.phase == .Ready
		when MUTANT == "confirm_undrawn" {
			ready = ready || c.phase == .Armed
		}
		if ready {
			if e.live {
				return {phase = .Sent, run = c.run}, true
			}
			next = {}
		}
	case .Back:
		if armed {next = {}}
	case .Data:
		if armed && !e.live {next = {}}
	case .Posted:
		if c.phase == .Sent && c.ticket == 0 && e.ticket != 0 {next.ticket = e.ticket}
	case .Refused:
		if c.phase == .Sent && c.ticket == 0 {next = {}}
	case .Outcome:
		if c.phase == .Sent && c.ticket != 0 && e.ticket == c.ticket {next = {}}
	}
	return next, false
}
