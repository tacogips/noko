package runhost

import fpl "../flowplan"

// Each value borrows the runtime selectors through physical worker join.
// Presence bits distinguish omitted rights from a typed but empty grant.
Docs_Grant :: struct {
	operation: type_of(fpl.docs_operation("")),
	account, apply, confirm: string,
	read_grant: string,
	has_read: bool,
}

Sheets_Grant :: struct {
	operation: type_of(fpl.sheets_operation("")),
	account, apply, confirm: string,
	read_grant: string,
	has_read: bool,
}

Drive_Grant :: struct {
	operation: type_of(fpl.drive_operation("")),
	account, apply, confirm: string,
	read_grant, create_grant, overwrite_grant: string,
	has_read, has_create, has_overwrite: bool,
}

Calendar_Grant :: struct {
	operation: type_of(fpl.calendar_operation("")),
	account, apply, confirm: string,
}

Gmail_Action_Grant :: struct {
	operation: type_of(fpl.gmail_action_operation("")),
	account, apply, confirm: string,
	create_grant, reader_grant, target: string,
	has_create, has_reader, has_target, store_read: bool,
	allowance: Productivity_Allowance,
}
