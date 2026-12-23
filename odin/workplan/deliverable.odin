package workplan

// Static admission of the three deliverable actions. They are kept apart from
// Operation so the earlier ordinals and every exhaustive switch over them stay
// unchanged. Admission needs no store and no clock. A grant names exactly one
// action and one topic. Only a record writes. Reads carry no grant at all.

import wb "../workboard"

DELIVERABLE_PREFIX :: "noko.work."

Deliverable_Op :: enum u8 {
	Record,
	List,
	Verify,
}

@(rodata)
DELIVERABLE_NAMES := [Deliverable_Op]string {
	.Record = "deliverable-record",
	.List   = "deliverable-list",
	.Verify = "deliverable-verify",
}

deliverable_name :: proc "contextless" (op: Deliverable_Op) -> string {
	return DELIVERABLE_NAMES[op]
}

deliverable_parse :: proc "contextless" (name: string) -> (Deliverable_Op, bool) {
	for op in Deliverable_Op {
		if DELIVERABLE_NAMES[op] == name {return op, true}
	}
	return .Record, false
}

// Exact qualified ID noko.work.deliverable-ACTION.
deliverable_parse_id :: proc "contextless" (id: string) -> (Deliverable_Op, bool) {
	if len(id) <= len(DELIVERABLE_PREFIX) || id[:len(DELIVERABLE_PREFIX)] != DELIVERABLE_PREFIX {return .Record, false}
	return deliverable_parse(id[len(DELIVERABLE_PREFIX):])
}

deliverable_is_edit :: proc "contextless" (op: Deliverable_Op) -> bool {
	return op == .Record
}

// What the invocation carried for one deliverable action.
Deliverable_Cap :: struct {
	store:        bool,
	profile:      Binding,
	target:       Binding,
	write:        bool,
	op_grant:     Op_Grant,
	granted:      Deliverable_Op,
	topic:        wb.Topic_ID,
	has_expected: bool,
	expected:     u64,
}

// Same refusal order as admit. Reads reject any write option.
deliverable_admit :: proc(op: Deliverable_Op, topic: wb.Topic_ID, cap: Deliverable_Cap) -> Refusal {
	if !cap.store {return .Denied_Store}
	if !deliverable_is_edit(op) {
		if cap.write || cap.profile != .Absent || cap.target != .Absent || cap.op_grant != .Absent || cap.has_expected {return .Write_On_Read}
		return .None
	}
	if cap.profile != .Local {return .Denied_Profile}
	if cap.target != .Local {return .Denied_Target}
	if !cap.write {return .Denied_Write}
	if cap.op_grant != .Named || cap.granted != op {return .Denied_Operation}
	if cap.topic != topic {return .Denied_Topic}
	if !cap.has_expected {return .Denied_Version}
	return .None
}
