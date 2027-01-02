package runhost

// The permission of the steps of one run
// (docs/migration/noko-step-union.md section 5.1): what a request gives, what a
// plan needs, the one grant value built from a request and what a reopen does
// with its verdict. The seal and the admission rules are odin/stepgrant. Pure.

import fr "../flowrun"
import sg "../stepgrant"
import statestep "../statestep"

// What the request gives. A typed HTTP turn host counts as the agent. A reopen
// passes typed false: typed turns give no fresh authority there.
request_given :: proc(req: ^Request, typed: bool) -> (given: sg.Needs) {
	if req.has_grant || req.profile_mode || typed {given += {.Agent}}
	if req.commands {given += {.Command}}
	if req.state {given += {.Records}}
	if req.plugins {given += {.Plugin}}
	if req.containers {given += {.Container}}
	if req.git.on {
		given += {.Git}
		if req.git.push {given += {.Git_Push}}
	}
	return
}

// What the steps of one plan need.
plan_needs :: proc(plan: ^fr.Plan) -> (need: sg.Needs) {
	if plan.agents > 0 {need += {.Agent}}
	if plan.commands > 0 {need += {.Command}}
	if plan.records > 0 {need += {.Records}}
	if plan.plugins > 0 {need += {.Plugin}}
	if plan.containers > 0 {need += {.Container}}
	if plan.gits > 0 {need += {.Git}}
	if plan.pushes > 0 {need += {.Git, .Git_Push}}
	return
}

// The step authority of a kind. ok is false for kinds that need none: a call
// itself holds none (section 7). No default, so a new kind does not compile
// until its authority is decided.
kind_authority :: proc(kind: fr.Node_Kind) -> (sg.Authority, bool) {
	switch kind {
	case .Literal, .Pass, .Fail, .Sleep, .Data, .Workflow: return {}, false
	case .Agent: return .Agent, true
	case .Command: return .Command, true
	case .Records: return .Records, true
	case .Plugin: return .Plugin, true
	case .Container: return .Container, true
	case .Git: return .Git, true
	}
	return {}, false
}

// The run modes a run with step authority never takes.
step_modes_ok :: proc(req: Request) -> bool {
	return (req.op == .Run || req.op == .Resume) && !req.pause_uncertain && !req.profile_mode &&
		!req.progress.enabled && !req.has_snapshot && req.inputs.n_pairs == 0 && req.inputs.n_dependencies == 0 &&
		!req.durable_window && req.prompt == {} && len(req.allow_model) == 0
}

Grant_Scratch :: struct {
	allowances: [statestep.MAX_ALLOW]sg.Allowance,
}

// targets and scratch are owned by the caller for the life of the result. The
// result borrows req, endpoint, targets and scratch.
request_grant :: proc(req: ^Request, given: sg.Needs, endpoint: string, targets: [][32]u8, scratch: ^Grant_Scratch) -> sg.Grant {
	given := given
	// A typed turn host or a profile gives no local agent grant to seal.
	if !req.has_grant {given -= {.Agent}}
	g := sg.Grant{given = given}
	if .Agent in given {
		g.agent = {req.grant.executable, req.grant.working_dir, req.grant.home, req.grant.model}
	}
	if .Command in given {g.command_dir = req.command_dir}
	if .Records in given {
		g.records_dir = req.state_grant.dir
		count := clamp(req.state_grant.n, 0, len(scratch.allowances))
		for i in 0 ..< count {
			entry := req.state_grant.allow[i]
			scratch.allowances[i] = {u8(entry.kind), entry.name}
		}
		sg.sort_allowances(scratch.allowances[:count])
		g.allowances = scratch.allowances[:count]
	}
	if .Plugin in given {
		g.plugin_dir = req.plugin_dir
		g.targets = targets
	}
	if .Container in given {g.endpoint = endpoint}
	if .Git in given {g.repo = req.git.repo}
	return g
}

// The report code of a refusal.
verdict_code :: proc(v: sg.Verdict) -> string {
	return "push_denied" if v == .Push_Refused else "denied"
}

// Can this request match a plain seal at all? The grant value holds neither an
// allowed model nor profiles, so the seal alone would not notice them.
plain_request :: proc(req: ^Request) -> bool {
	return len(req.allow_model) == 0 && !req.profile_mode && (!req.has_grant || fr.grant_valid(&req.grant))
}

// The zero value refuses.
Resume_Gate :: enum u8 {
	Refuse,
	Proceed,
	Show,
}

// What a reopen does with its verdict (5.4 step 5). launches is need != {} or
// plan.calls > 0. pending is a wait that nobody has answered yet.
resume_gate :: proc "contextless" (
	op: Operation, given: sg.Needs, verdict: sg.Verdict, launches, pending, safety: bool,
) -> Resume_Gate {
	// A continue always launches, so it never takes the safety exception.
	if op == .Continue {
		return .Proceed if verdict == .Granted && launches else .Refuse
	}
	// A live pending wait is only redisplayed. It stands before the next rule,
	// because without a grant the verdict of such a run is a refusal.
	if op == .Resume && pending && !safety {
		return .Show if given == {} || verdict == .Granted else .Refuse
	}
	return .Proceed if verdict == .Granted || verdict == .Stop_Only else .Refuse
}
