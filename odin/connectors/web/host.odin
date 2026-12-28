package connector_web

import "core:mem"
import registry "../registry"
import store "../webcollect"
import transport "../transport"

Mutation_Request :: struct {
	method: Verb,
	url, body: string,
}

// All callbacks run synchronously. The host owns data and cancel through the
// command. A mutation callback consumes a grant bound to the exact request.
Host :: struct {
	data: rawptr,
	cancel: ^transport.Cancel,
	strategy_probe: store.Probe,
	strategy_probe_data: rawptr,
	mutation: proc(data: rawptr, request: Mutation_Request, cancel: ^transport.Cancel) -> bool,
	model_scope: proc(data: rawptr, request: Model_Request) -> bool,
	model_admit: proc(data: rawptr, request: Model_Request) -> Status,
	model_turn: proc(data: rawptr, request: Model_Request, text: string, cancel: ^transport.Cancel, allocator: mem.Allocator) -> (string, Status),
}

@(private)
registered_operation :: proc(id: string, effect: registry.Effect, scope: string) -> bool {
	f, found := registry.find("web")
	if !found || !f.any_host || f.local || f.configured_host || len(f.hosts) != 0 ||
	   len(f.credential_hosts) != 0 || f.credential_header != "" || f.credential_prefix != "" {
		return false
	}
	for op in f.operations {
		if op.id == id {return op.effect == effect && op.scope == scope}
	}
	return false
}

@(private)
open_web_client :: proc(client: ^transport.Client) -> bool {
	f, found := registry.find("web")
	return found && transport.client_open(client, {any_host = f.any_host}) == .None
}
