package stepgrant

// The zero value refuses.
Verdict :: enum u8 {
	Refused,      // "denied"
	Granted,      // launch with live authority
	Stop_Only,    // settle the run, start nothing
	Push_Refused, // "push_denied": only the push permission is missing
}

@(private)
mismatch :: proc "contextless" (need, given: Needs) -> Verdict {
	if need - given == {.Git_Push} && given - need == {} {return .Push_Refused}
	return .Refused
}

// A new run.
admit_run :: proc "contextless" (need, given: Needs) -> Verdict {
	if !valid_needs(need) || !valid_needs(given) {return .Refused}
	if given == need {return .Granted}
	return mismatch(need, given)
}

// A resume, continue or reconcile. same_seal is the comparison of the stored
// value with seal of the supplied grant. safety is false for a reconcile.
admit_resume :: proc "contextless" (need, given: Needs, same_seal, safety: bool) -> (verdict: Verdict, live: Needs) {
	if !valid_needs(need) || !valid_needs(given) {return .Refused, {}}
	if given == {} {
		if need == {} {return .Granted, {}}
		if safety {return .Stop_Only, {}}
		return .Refused, {}
	}
	if given != need {return mismatch(need, given), {}}
	if !same_seal {return .Refused, {}}
	if safety {return .Granted, {}}
	return .Granted, need
}

// The authority of a child. ok is false unless child is a subset of parent.
narrow :: proc "contextless" (parent, child: Needs) -> (Needs, bool) {
	if !valid_needs(parent) || !valid_needs(child) {return {}, false}
	if child - parent != {} {return {}, false}
	return child, true
}
