package turnproposal

// The caller supplies independently verified identities and trusted seconds.
// Extra dispatch time covers the five-second catalog guard and second truncation.
DISPATCH_MARGIN :: i64(6)
MAX_PENDING_AGE :: i64(86400)

live_at :: proc(now, since, lease, grant, service: i64, dispatch: bool) -> bool {
	if now <= 0 || since <= 0 || now < since || now - since >= MAX_PENDING_AGE ||
	   now >= lease || now >= grant || service != 0 && now >= service {return false}
	return !dispatch || (lease - now > DISPATCH_MARGIN && grant - now > DISPATCH_MARGIN)
}

Receipt_Observation :: enum {Unknown, Missing, Exact}
Receipt_Action :: enum {Unresolved, Revalidate, Reconcile}

// Reading a receipt never confers fresh authority. A missing receipt is
// actionable only before acknowledgement and under the same writer fence.
receipt_action :: proc(prepared, acknowledged: bool, observation: Receipt_Observation) -> Receipt_Action {
	if !prepared {return .Unresolved}
	switch observation {
	case .Unknown: return .Unresolved
	case .Missing: return .Unresolved if acknowledged else .Revalidate
	case .Exact: return .Reconcile
	}
	return .Unresolved
}

dispatch_allowed :: proc(prepared, approved, exact_token, live: bool, observation: Receipt_Observation) -> bool {
	return prepared && approved && exact_token && live && observation == .Missing
}
