package main

// External use of the public editor decisions.

import "core:fmt"
import "core:os"
import we "../../../odin/webeditor"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

main :: proc() {
	route := we.match("GET", "/api/v1/workflow-editor/launches/abc")
	check(route.op == .Launch_Status && we.text(&route.a) == "abc", "route")
	check(we.match("GET", "/api/v1/workflow-editor/launches/abc?x").op == .None, "query")
	body := `{"expectedRevision":"r"}`
	request, ok := we.decode_request(transmute([]u8)body, {.Expected_Revision}, {.Expected_Revision})
	check(ok && we.text(&request.revision) == "r", "request")

	registry := new(we.Registry)
	defer free(registry)
	we.registry_init(registry, 1, we.SESSIONS)
	launch, session, execution: we.Token
	launch[0], session[0], execution[0] = 'l', 's', 'e'
	slot, reserved := we.reserve(registry, launch, session, "demo", "demo", {})
	check(reserved == .Accepted, "reserve")
	ticket, issued := we.issue(registry, slot, execution, "step", "node")
	check(issued, "issue")
	we.drain(registry)
	check(!we.settle(registry, ticket, true, true), "late settlement")
	check(registry.sessions[slot].state == .Cancelled, "drain")
	_, refused := we.reserve(registry, execution, launch, "demo", "demo", {})
	check(refused == .Unavailable, "revoked")
	fmt.println("consumer ok")
}
