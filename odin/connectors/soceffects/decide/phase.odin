// Delivery decisions shared by native social connector adapters.
package social_phase

Digest :: [32]u8
Intent_ID :: [16]u8

Family :: enum u8 {
	Invalid, X, YouTube, Thread, Instagram, TikTok_Business, Google_Marketing,
	Google_Analytics, Meta_Marketing,
}

Category :: enum u8 {
	Invalid, Denied, Unsent, Rejected, Pending, Complete, Partial, Unknown,
}

Identity :: struct {
	plan: Digest,
	phase: u32, // one-based ordinal; zero is never a phase
	generation: Digest,
}

State :: struct {
	id: Identity,
	stage: Stage,
	result: Category,
}

Stage :: enum u8 {Invalid, Ready, Claimed, Observed, Published}
Event :: enum u8 {Invalid, Start, Durable_Claim, Wire_Observation, Durable_Receipt}
Decision :: enum u8 {Stop, Claim, Submit, Publish, Next}

Observation :: struct {
	id: Identity,
	event: Event,
	result: Category,
}

advance :: proc(state: State, observation: Observation) -> (State, Decision) {
	if state.id.plan == {} || state.id.phase == 0 || state.id.generation == {} ||
	   observation.id != state.id {return state, .Stop}
	next := state
	switch observation.event {
	case .Invalid:
	case .Start:
		if state.stage == .Ready && observation.result == .Invalid {return state, .Claim}
	case .Durable_Claim:
		if state.stage == .Ready && observation.result == .Invalid {
			next.stage = .Claimed
			return next, .Submit
		}
	case .Wire_Observation:
		if state.stage == .Claimed && observation.result >= .Unsent && observation.result <= .Unknown {
			next.stage = .Observed
			next.result = observation.result
			return next, .Publish
		}
	case .Durable_Receipt:
		if state.stage == .Observed && observation.result == state.result &&
		   state.result >= .Unsent && state.result <= .Unknown {
			next.stage = .Published
			return next, (.Next if state.result == .Complete else .Stop)
		}
	}
	return state, .Stop
}
