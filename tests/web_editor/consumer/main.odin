package main

// External use of the public editor decisions. `refuse-allocation` gives the
// registry an allocator that has no memory, which must end the run before the
// registry is used or released.

import "base:runtime"
import "core:fmt"
import "core:os"
import we "../../../odin/webeditor"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

REFUSED_EXIT :: 3

// An allocator with no memory. A release through it is a defect of the caller.
refusing :: proc(
	data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return nil, .Out_Of_Memory
	case .Free, .Free_All:
		fmt.eprintln("consumer failed: invalid release")
		os.exit(1)
	}
	return nil, .Mode_Not_Implemented
}

main :: proc() {
	route := we.match("GET", "/api/v1/workflow-editor/launches/abc")
	check(route.op == .Launch_Status && we.text(&route.a) == "abc", "route")
	check(we.match("GET", "/api/v1/workflow-editor/launches/abc?x").op == .None, "query")
	LABEL :: "r0123456789abcdef0123456789abcdef"
	RECORD :: "/api/v1/workflow-editor/recorded-launches/" + LABEL
	RECEIPT :: "/api/v1/workflow-editor/receipts/" + LABEL
	route = we.match("POST", RECORD)
	check(route.op == .Recorded_Start && we.op_is_post(route.op) && we.text(&route.a) == LABEL, "recorded route")
	route = we.match("GET", RECEIPT)
	check(route.op == .Receipt_Read && !we.op_is_post(route.op) && we.text(&route.a) == LABEL, "receipt route")
	check(we.match("POST", RECEIPT).op == .None && we.match("GET", RECORD).op == .None, "receipt verbs")
	check(we.match("GET", RECEIPT + "/step").op == .None && we.match("GET", RECEIPT + "?x").op == .None,
	      "receipt aliases")
	body := `{"expectedRevision":"r"}`
	request, ok := we.decode_request(transmute([]u8)body, {.Expected_Revision}, {.Expected_Revision})
	check(ok && we.text(&request.revision) == "r", "request")

	allocator := context.allocator
	if len(os.args) == 2 && os.args[1] == "refuse-allocation" {allocator = {procedure = refusing}}
	registry, failed := new(we.Registry, allocator)
	if failed != nil || registry == nil {
		fmt.eprintln("consumer refused: registry allocation")
		os.exit(REFUSED_EXIT)
	}
	defer free(registry, allocator)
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
