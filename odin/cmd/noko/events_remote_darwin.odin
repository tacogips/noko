#+build darwin
package main

import "core:mem"
import evs "../../eventsserve"

// Provider state lives until close, after the owner has cancelled and joined
// the exchange. Open, current, recover and settled run on the owner thread.
Ees_Remote_Driver :: struct {
	user: rawptr,
	open: proc(user: rawptr, host: ^Ees_Sources, reader: ^Ees_Reader, a: mem.Allocator) -> (rawptr, bool),
	current: proc(state: rawptr) -> bool,
	recover: proc(state: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation,
	exchange: proc(user: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation,
	settled: proc(state: rawptr, position: evs.Remote_Position) -> bool,
	close: proc(state: rawptr) -> bool,
}

Ees_Remote_Drivers :: [evs.Remote_Operation]Ees_Remote_Driver

Ees_Remote_Origin :: struct {
	base: string,
	base_fd: i32, // borrowed until owner teardown
	descriptor: evs.Remote_Descriptor,
	ticket: evs.Remote_Ticket,
	route: evs.Remote_Route,
	semantic: evs.Digest,
	grant_digest: evs.Digest,
}
