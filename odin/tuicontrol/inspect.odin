package tuicontrol

// The complete selection travels with each request and result.
Inspect_Pane :: enum u8 {Menu, Agents, Activity, Plugins, Settings, Work, Workflows}
Inspect_Kind :: enum u8 {
	None, Mesh_Node, Quota, Drones, Drone, Board_Drones, Board_Drone,
	Runs, Run, Run_Step, Plugin_List, Plugin, Plugin_Policy, Profile, Board, Task, Notes, Note,
	Workflow, Versions, Compare_From, Compare_To, Comparison, More,
}

Inspect_Key :: struct {
	kind: Inspect_Kind,
	id: [256]u8,
	length: u16,
	number, other: i64,
	identity: [8]u64,
	digest, provenance: [32]u8,
	revision: i64,
	manifest: [64]u8,
}

inspect_key :: proc(kind: Inspect_Kind, id := "", number: i64 = 0) -> Inspect_Key {
	if len(id) > len(Inspect_Key{}.id) {return {}}
	key := Inspect_Key{kind = kind, length = u16(len(id)), number = number}
	copy(key.id[:], id)
	return key
}

// Borrows the key.
inspect_id :: proc(key: ^Inspect_Key) -> string {
	return string(key.id[:min(int(key.length), len(key.id))])
}

Inspect_Stamp :: struct {
	session, ticket: u64,
	pane: Inspect_Pane,
	subject: Inspect_Key,
	cursor: i64,
}

inspect_request :: proc(stamp: ^Inspect_Stamp, pane: Inspect_Pane, subject: Inspect_Key, cursor: i64) -> bool {
	if stamp.session == 0 || stamp.ticket == max(u64) {return false}
	stamp^ = {stamp.session, stamp.ticket + 1, pane, subject, cursor}
	return true
}

inspect_current :: proc(active, result: Inspect_Stamp) -> bool {
	return active.session != 0 && active.ticket != 0 && active == result
}
