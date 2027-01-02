#+build darwin
package main

// The catalog route of routine steps in a durable run. runhost must not import
// the catalog, so it is injected here.

import "core:time"
import routine "../../routine"
import statestephost "../../statestep/host"

// The catalog has one owner at a time, so a busy one is tried again.
STATE_LINK_WAIT :: 2 * time.Second
STATE_LINK_PAUSE :: 20 * time.Millisecond

// Holds the catalog admission until body returns. A nil link means that no live
// matching definition could be read.
@(private = "file")
state_link_with :: proc(_: rawptr, authority: [16]u8, workflow: string, sequence: i64, criteria, instruction: string,
	data: rawptr, body: proc(data: rawptr, link: ^routine.Link)) {
	start := time.tick_now()
	admission: Routine_Admission
	for {
		routine_admit(&admission, ROUTINE_PRINCIPAL, authority, workflow, sequence, routine_offer(criteria, instruction))
		if admission.admitted || !admission.has_root || admission.has_owner || time.tick_since(start) >= STATE_LINK_WAIT {break}
		routine_admission_close(&admission)
		time.sleep(STATE_LINK_PAUSE)
	}
	defer routine_admission_close(&admission)
	link: ^routine.Link
	if admission.admitted {link = &admission.link}
	body(data, link)
}

state_route_link :: proc() -> statestephost.Route_Link {
	return {with = state_link_with}
}
