package workflowcall

// What one try of a call looks like in the store: no record, a record without a
// journal (nothing was launched), a record with a journal, or unreadable.
Try_State :: enum u8 {Absent, Debris, Published, Uncertain}

Action :: enum u8 {Create, Reopen, Refuse, Uncertain}

// What the reservation record of one try reads as. Foreign is a sound record of
// another call. Unreadable is a read that proves nothing.
Record_State :: enum u8 {Missing, Valid, Damaged, Foreign, Unreadable}

// The journal under the child path derived from the try's name.
Journal_State :: enum u8 {Absent, Present, Unreadable}

// The journal is looked for whatever the record says, because the record is not
// proof that nothing was published. A journal that no sound record of this call
// accounts for is conflicting evidence. A later try may be created only after a
// proven absence of the journal.
try_state :: proc "contextless" (record: Record_State, journal: Journal_State) -> Try_State {
	if record == .Unreadable || record == .Foreign || journal == .Unreadable {return .Uncertain}
	if journal == .Present {
		return .Published if record == .Valid else .Uncertain
	}
	return .Absent if record == .Missing else .Debris
}

// The tries are looked at in order. Nothing is created when any earlier try
// could have a journal.
decide :: proc(tries: [MAX_TRIES]Try_State) -> (action: Action, try: int) {
	for state, i in tries {
		switch state {
		case .Absent: return .Create, i
		case .Published: return .Reopen, i
		case .Uncertain: return .Uncertain, i
		case .Debris:
		}
	}
	return .Refuse, 0
}

// The decision the host acts on. Tries are made in order, so evidence behind an
// absent try means that an earlier reservation was lost: nothing is created
// then. A caller must have looked at every try it reports as absent.
decide_call :: proc(tries: [MAX_TRIES]Try_State) -> (action: Action, try: int) {
	action, try = decide(tries)
	if action != .Create {return}
	for i in try + 1 ..< MAX_TRIES {
		if tries[i] != .Absent {return .Uncertain, try}
	}
	return
}

// How a child run ended. Uncertain covers every state that is not proven.
Child_End :: enum u8 {Succeeded, Failed, Step_Limit, Timeout, Cancelled, Exhausted, Internal, Uncertain}

// Tags are not stored; the lower snake case names are.
Reason :: enum u8 {
	None,
	Child_Failed, Child_Step_Limit, Child_Timeout, Child_Cancelled, Child_Exhausted, Child_Internal, Child_Refused,
	Result_Size,
	Input_Json, Input_Object, Input_Count, Input_Name, Input_Value, Input_Unknown, Input_Missing,
	Call_Limit,
}

Outcome :: enum u8 {Done, Failed, Stopped, Lost}

// The end of a child that may be consumed. A terminal head rebuilt from the
// journal proves no publication: without its acknowledgement it is unproven.
consumed_end :: proc "contextless" (end: Child_End, acknowledged: bool) -> Child_End {
	return end if acknowledged else .Uncertain
}

// size is the length of the child's final text, limit the byte limit of the
// calling step. An unproven child is never a definite outcome.
settle :: proc(end: Child_End, parent_stopped: bool, size, limit: int) -> (Outcome, Reason) {
	if end == .Uncertain {return .Lost, .None}
	if end == .Succeeded {
		if size >= 1 && size <= limit {return .Done, .None}
		return .Failed, .Result_Size
	}
	if parent_stopped {return .Stopped, .None}
	reason: Reason
	#partial switch end {
	case .Failed: reason = .Child_Failed
	case .Step_Limit: reason = .Child_Step_Limit
	case .Timeout: reason = .Child_Timeout
	case .Cancelled: reason = .Child_Cancelled
	case .Exhausted: reason = .Child_Exhausted
	case .Internal: reason = .Child_Internal
	}
	return .Failed, reason
}

@(private)
reason_name :: proc "contextless" (why: Reason) -> string {
	switch why {
	case .None: return ""
	case .Child_Failed: return "child_failed"
	case .Child_Step_Limit: return "child_step_limit"
	case .Child_Timeout: return "child_timeout"
	case .Child_Cancelled: return "child_cancelled"
	case .Child_Exhausted: return "child_exhausted"
	case .Child_Internal: return "child_internal"
	case .Child_Refused: return "child_refused"
	case .Result_Size: return "result_size"
	case .Input_Json: return "input_json"
	case .Input_Object: return "input_object"
	case .Input_Count: return "input_count"
	case .Input_Name: return "input_name"
	case .Input_Value: return "input_value"
	case .Input_Unknown: return "input_unknown"
	case .Input_Missing: return "input_missing"
	case .Call_Limit: return "call_limit"
	}
	return ""
}

// The stored evidence of a failed call: fixed words and a child name only. The
// name is left out when no child was named. 0 for None.
render_failure :: proc(dst: ^[EVIDENCE_BYTES]u8, why: Reason, name: Call_Name) -> int {
	word := reason_name(why)
	if word == "" {return 0}
	n := copy(dst[:], `{"status":"failed","op":"workflow","reason":"`)
	n += copy(dst[n:], word)
	n += copy(dst[n:], `"`)
	if name != {} {
		leaf: [34]u8
		n += copy(dst[n:], `,"call":"`)
		n += copy(dst[n:], entry_name('c', name, &leaf))
		n += copy(dst[n:], `"`)
	}
	n += copy(dst[n:], `}`)
	return n
}
