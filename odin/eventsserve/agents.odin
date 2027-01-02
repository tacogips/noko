package eventsserve

// Decisions of events that start agent workflows
// (docs/migration/noko-events-agents.md). Pure: who may launch, how much access,
// and the order of the receipt and the child process.

// The verb of the child that runs one workflow. Absent from help.
CHILD_VERB :: "__agent-run"
MAX_AGENT_RUNS :: 4
MAX_AGENT_STEPS :: 256
MAX_AGENT_DEADLINE_MS :: 86_399_000
DEFAULT_AGENT_DEADLINE_MS :: 300_000

// Mutation controls of the gate. The shipped build has the empty value.
MUTANT :: #config(EVENTS_AGENTS_MUTANT, "")

#assert(
	MUTANT == "" || MUTANT == "ignore_grant" || MUTANT == "ignore_limit" || MUTANT == "spawn_unrecorded" ||
	MUTANT == "first_receipt" || MUTANT == "ignore_stop",
)

// Unstated: a receipt written before this field existed, or a level that cannot
// be expressed. The zero value never permits.
Agent_Access :: enum u8 {
	Unstated,
	None,
	Read_Only,
	Workspace_Write,
	Danger_Full_Access,
}

agent_access_name :: proc "contextless" (a: Agent_Access) -> string {
	switch a {
	case .Unstated:
		return ""
	case .None:
		return "none"
	case .Read_Only:
		return "read-only"
	case .Workspace_Write:
		return "workspace-write"
	case .Danger_Full_Access:
		return "danger-full-access"
	}
	return ""
}

// "none" and the three levels, as stored in a receipt.
agent_access_parse :: proc "contextless" (text: string) -> (Agent_Access, bool) {
	switch text {
	case "none":
		return .None, true
	case "read-only":
		return .Read_Only, true
	case "workspace-write":
		return .Workspace_Write, true
	case "danger-full-access":
		return .Danger_Full_Access, true
	}
	return .Unstated, false
}

// The three levels only, as given to --max-agent-sandbox.
agent_level_parse :: proc "contextless" (text: string) -> (Agent_Access, bool) {
	a, ok := agent_access_parse(text)
	if !ok || a == .None {
		return .Unstated, false
	}
	return a, true
}

@(private)
agent_level_ranked :: proc "contextless" (a: Agent_Access) -> bool {
	return a >= .Read_Only && a <= .Danger_Full_Access
}

// agents: the plan has an agent node. level: the highest level of them.
Agent_Facts :: struct {
	agents, mock, granted, route_ok: bool,
	level, limit:                    Agent_Access,
}

Agent_Verdict :: enum u8 {
	Refused,
	In_Process,
	Launch,
	Mock,
	Not_Granted,
	Above_Limit,
	Route,
}

// First match wins. Only the last line permits a launch.
agent_verdict :: proc "contextless" (f: Agent_Facts) -> Agent_Verdict {
	if !f.agents {
		return .In_Process
	}
	if f.mock {
		return .Mock
	}
	when MUTANT != "ignore_grant" {
		if !f.granted {
			return .Not_Granted
		}
	}
	if !agent_level_ranked(f.level) || !agent_level_ranked(f.limit) {
		return .Refused
	}
	when MUTANT != "ignore_limit" {
		if f.level > f.limit {
			return .Above_Limit
		}
	}
	if !f.route_ok {
		return .Route
	}
	return .Launch
}

// The receipt reason of a refusal. Empty for the two verdicts that run.
agent_verdict_reason :: proc "contextless" (v: Agent_Verdict) -> string {
	switch v {
	case .Refused:
		return "workflow admission failed"
	case .Mock:
		return "mock agent execution unavailable"
	case .Not_Granted:
		return "agent launch not granted"
	case .Above_Limit:
		return "agentSandbox exceeds the launch grant"
	case .Route:
		return "agentSandbox not supported by the granted agent"
	case .In_Process, .Launch:
		return ""
	}
	return "workflow admission failed"
}

// The order of one launch: the receipt is durable before a child exists.
Launch_Phase :: enum u8 {
	Idle,
	Recorded,
	Started,
	Kept,
	Corrected,
}

Launch_Event :: enum u8 {
	Recorded,
	Spawned,
	Spawn_Failed,
	Confirmed,
	Absent,
	Uncertain,
}

// Asked after the slot and the run number are taken and immediately before the
// first receipt line. A stop that arrived meanwhile leaves no line, so the
// event is delivered again.
launch_may_record :: proc "contextless" (phase: Launch_Phase, stopped: bool) -> bool {
	when MUTANT == "ignore_stop" {
		return phase == .Idle
	} else {
		return phase == .Idle && !stopped
	}
}

// False leaves the phase unchanged and forbids the effect.
launch_step :: proc "contextless" (phase: ^Launch_Phase, event: Launch_Event) -> bool {
	switch phase^ {
	case .Idle:
		if event == .Recorded {
			phase^ = .Recorded
			return true
		}
		when MUTANT == "spawn_unrecorded" {
			if event == .Spawned {
				phase^ = .Started
				return true
			}
		}
	case .Recorded:
		#partial switch event {
		case .Spawned:
			phase^ = .Started
			return true
		case .Spawn_Failed:
			phase^ = .Corrected
			return true
		}
	case .Started:
		#partial switch event {
		case .Confirmed, .Uncertain:
			phase^ = .Kept
			return true
		case .Absent:
			phase^ = .Corrected
			return true
		}
	case .Kept, .Corrected:
	}
	return false
}
