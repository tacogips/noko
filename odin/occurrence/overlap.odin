package occurrence

// Overlap policy resolution and admission projection. Follows noko-routine at
// a5e62e1. The projections are informational. Nothing here keeps run counters.

Policy :: enum u8 {
	Skip,
	Cancel_Running,
	Queue,
	Concurrent,
}

Origin :: enum u8 {
	Binding,
	Workflow,
	Default,
}

// Raw settings at one layer. Empty policy means absent.
Layer :: struct {
	policy:         string,
	has_queued:     bool,
	max_queued:     u32,
	has_concurrent: bool,
	max_concurrent: u32,
}

// Validated settings. A zero cap means no cap and only the cap of the
// effective policy is kept.
Resolved :: struct {
	policy:         Policy,
	origin:         Origin,
	max_queued:     u32,
	max_concurrent: u32,
}

policy_name :: proc "contextless" (p: Policy) -> string {
	switch p {
	case .Skip:
		return "skip"
	case .Cancel_Running:
		return "cancelRunning"
	case .Queue:
		return "queue"
	case .Concurrent:
		return "concurrent"
	}
	return "skip"
}

origin_name :: proc "contextless" (o: Origin) -> string {
	switch o {
	case .Binding:
		return "binding"
	case .Workflow:
		return "workflow"
	case .Default:
		return "default"
	}
	return "default"
}

// An explicit binding policy replaces the whole workflow layer. Otherwise the
// workflow policy or default skip applies and each supplied binding limit
// overrides its workflow limit. Every effective limit is validated even when
// the policy ignores it. An unknown effective policy is refused.
resolve :: proc "contextless" (binding, workflow: Layer) -> (r: Resolved, err: Error) {
	eff: Layer
	if binding.policy != "" {
		eff = binding
		r.origin = .Binding
	} else {
		eff = workflow
		r.origin = .Workflow if workflow.policy != "" else .Default
		if binding.has_queued {
			eff.has_queued, eff.max_queued = true, binding.max_queued
		}
		if binding.has_concurrent {
			eff.has_concurrent, eff.max_concurrent = true, binding.max_concurrent
		}
	}
	switch eff.policy {
	case "", "skip":
		r.policy = .Skip
	case "cancelRunning":
		r.policy = .Cancel_Running
	case "queue":
		r.policy = .Queue
	case "concurrent":
		r.policy = .Concurrent
	case:
		return {}, .Invalid_Policy
	}
	if (eff.has_queued && eff.max_queued == 0) || (eff.has_concurrent && eff.max_concurrent == 0) {
		return {}, .Invalid_Limit
	}
	if r.policy == .Queue {
		r.max_queued = eff.max_queued if eff.has_queued else 1
	}
	if r.policy == .Concurrent && eff.has_concurrent {
		r.max_concurrent = eff.max_concurrent
	}
	return r, .None
}

Decision :: enum u8 {
	Start,
	Skip,
	Cancel_And_Start,
	Enqueue,
	Reject_Full,
}

decision_name :: proc "contextless" (d: Decision) -> string {
	switch d {
	case .Start:
		return "start"
	case .Skip:
		return "skip"
	case .Cancel_And_Start:
		return "cancel_and_start"
	case .Enqueue:
		return "enqueue"
	case .Reject_Full:
		return "full"
	}
	return "skip"
}

Counts :: struct {
	active: u32,
	queued: u32,
}

// Applies the policy once to the supplied counts.
admit :: proc "contextless" (r: Resolved, in_: Counts) -> (d: Decision, out: Counts) {
	out = in_
	switch r.policy {
	case .Concurrent:
		if r.max_concurrent != 0 && in_.active >= r.max_concurrent {
			return .Skip, out
		}
		if out.active < max(u32) {
			out.active += 1
		}
		return .Start, out
	case .Cancel_Running:
		d = .Start if in_.active == 0 else .Cancel_And_Start
		out.active = 1
		return d, out
	case .Skip:
		if in_.active == 0 {
			out.active = 1
			return .Start, out
		}
		return .Skip, out
	case .Queue:
		if in_.active == 0 {
			out.active = 1
			return .Start, out
		}
		if in_.queued < r.max_queued {
			out.queued += 1
			return .Enqueue, out
		}
		return .Reject_Full, out
	}
	return .Skip, out
}

// True when the decision permits one pending event.
admits_event :: proc "contextless" (d: Decision) -> bool {
	return d == .Start || d == .Cancel_And_Start || d == .Enqueue
}
