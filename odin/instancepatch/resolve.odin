package instancepatch

// One durable run has one grant with one route, model and effort, so every agent
// node must ask for the same three. proofs/Resolve.lean states the model rule.

import fp "../flowplan"

Grant_Kind :: enum u8 {
	Legacy_Claude,
	Medium_Profile, // Claude Code or Codex profile, always at medium effort
	Plain_Profile, // a route without an effort setting
}

// model may be empty for Legacy_Claude only.
Offer :: struct {
	backend, model: string,
	kind:           Grant_Kind,
}

// model borrows the offer or the settings.
Choice :: struct {
	model:         string,
	effort_medium: bool,
}

resolve :: proc(plan: ^fp.Plan, s: ^Settings, offer: Offer) -> (Choice, Fault) {
	summary, ok := fp.summary(plan)
	if !ok { return {}, .Corrupt }
	patches: [128]Node_Setting // one per agent node, empty when unpatched
	agents := 0
	for i in 0 ..< summary.nodes {
		view, found := fp.node(plan, fp.Node_Index(i))
		if !found || view.kind != .Agent { continue }
		if agents == len(patches) { return {}, .Too_Large }
		patches[agents], _ = setting_of(s, view.id)
		agents += 1
	}
	list := patches[:agents]
	for patch in list {
		if patch.backend != "" && patch.backend != offer.backend { return {}, .Backend_Conflict }
	}
	model := offer.model
	for patch, i in list {
		need := patch.model if patch.model != "" else offer.model
		if i == 0 { model = need }
		if need != model || (offer.model != "" && need != offer.model) { return {}, .Model_Conflict }
	}
	stated, medium := 0, 0
	for patch in list {
		if patch.effort != "" { stated += 1 }
		if patch.effort == "medium" { medium += 1 }
	}
	if stated != medium { return {}, .Effort_Conflict }
	switch offer.kind {
	case .Medium_Profile:
		return {model, true}, .None
	case .Plain_Profile:
		if stated > 0 { return {}, .Effort_Conflict }
		return {model, false}, .None
	case .Legacy_Claude:
		if stated == 0 { return {model, false}, .None }
		if stated != agents { return {}, .Effort_Conflict }
		if model == "" { return {}, .Effort_Needs_Model }
		return {model, true}, .None
	}
	return {}, .Corrupt
}
