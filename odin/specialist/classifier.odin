package specialist

CLASSIFIER_CANDIDATES :: 64

Classifier_Kind :: enum {Claim, Clarify, Status}

Classifier_Vote :: struct {
	id: string,
	kind: Classifier_Kind,
}

Classifier_Candidate :: struct {
	id, workflow: string,
}

Classifier_Outcome :: enum {Unclaimed, Needs_Clarification, Routing_Clarification, Status, Selected}

Classifier_Decision :: struct {
	outcome: Classifier_Outcome,
	winner: int, // index in eligible, meaningful only for Selected
}

classifier_index :: proc(eligible: []Classifier_Candidate, id: string) -> int {
	for candidate, i in eligible {
		if id == candidate.id {return i}
	}
	return -1
}

// Selection uses only the operator's eligible list and priority. Votes carry
// no authority and ineligible votes have no effect.
classifier_decide :: proc(route: Matrix_Route, eligible: []Classifier_Candidate, priority: []string, votes: []Classifier_Vote) -> Classifier_Decision {
	if route != .Work {return {outcome = .Status}}
	status, clarify := false, false
	winner, best := -1, len(priority)
	for vote in votes {
		i := classifier_index(eligible, vote.id)
		if i < 0 {continue}
		switch vote.kind {
		case .Status: status = true
		case .Clarify: clarify = true
		case .Claim:
			rank := len(priority)
			for id, j in priority {
				if vote.id == id {rank = j; break}
			}
			if winner < 0 || rank < best || (rank == best && vote.id < eligible[winner].id) {
				winner, best = i, rank
			}
		}
	}
	if status {return {outcome = .Routing_Clarification if winner >= 0 else .Status}}
	if winner >= 0 {return {.Selected, winner}}
	return {outcome = .Needs_Clarification if clarify else .Unclaimed}
}
