#+build darwin
package main

import "core:crypto/cert_store"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import chat "../../connectors/eventchat"
import transport "../../connectors/transport"
import ds "../../datastep"
import catalog "../../catalog"
import evs "../../eventsserve"
import "../../hookintake"
import rh "../../runhost"
import task "../../taskcommand"

@(private)
EES_REPLY_TEST_CUTS :: #config(EES_REPLY_TEST_CUTS, false)

when EES_REPLY_TEST_CUTS {
	Ees_Reply_Test_Transport :: struct {
		roots: cert_store.Store,
		grants: [1]transport.Test_Grant,
		setup: transport.Test_Setup,
	}

	ees_reply_test_transport_open :: proc(f: ^Ees_Reply_Test_Transport) -> bool {
		port, valid := strconv.parse_u64(ees_env("NOKO_REPLY_TEST_PORT"))
		if !valid || port == 0 || port > 65535 do return false
		pem, err := os.read_entire_file(ees_env("NOKO_REPLY_TEST_CA"), context.allocator)
		if err != nil do return false
		defer delete(pem)
		cert_store.init(&f.roots)
		if cert_store.append_pem(&f.roots, pem) != nil {
			cert_store.destroy(&f.roots)
			return false
		}
		f.grants[0] = {"api.fixture.test", {127,0,0,1}, u16(port), false}
		f.setup = {grants = f.grants[:], roots = &f.roots,
			resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
		return true
	}

	ees_reply_test_transport_close :: proc(f: ^Ees_Reply_Test_Transport) {
		cert_store.destroy(&f.roots)
	}
}

// Compiled out of the production command. The fixture runs the same dispatch,
// transaction, and connector paths with local TLS peers.
@(private)
ees_reply_test_cut :: proc(point: string) {
	when EES_REPLY_TEST_CUTS {
		if ees_env("NOKO_REPLY_TEST_CUT") == point do posix._exit(86)
	} else {
		_ = cert_store.init
		_ = os.exit
		_ = strconv.parse_u64_maybe_prefixed
	}
}

@(private)
ees_reply_drive :: proc(job: ^Ees_Reply_Run, custody: ^rh.Inbound_Custody, progress: rh.Inbound_Progress) -> rh.Inbound_Status {
	activated := rh.inbound_activate(custody, job.binding, progress, ees_reply_now())
	if activated != .Committed {
		return ees_reply_reconcile_live(job, custody, progress, activated)
	}
	ees_reply_test_cut("activated")
	result := ees_reply_steps(job, custody)
	// D proves that no attempt exists before settling pending as no_effect.
	// A lost persistence result is recovered after dropping custody.
	return ees_reply_reconcile_live(job, custody, progress, result)
}

@(private)
ees_reply_reconcile_live :: proc(job: ^Ees_Reply_Run, custody: ^rh.Inbound_Custody, progress: rh.Inbound_Progress,
	status: rh.Inbound_Status) -> rh.Inbound_Status {
	#partial switch status {
	case .Denied, .Unknown, .Conflict, .Unavailable:
		recovered := rh.inbound_abandon(custody, job.binding, progress, ees_reply_now())
		if ees_reply_status(recovered) == .Ok do return recovered
	}
	return status
}

@(private)
Ees_Reply_Work :: struct {
	started: time.Tick,
}

@(private)
ees_reply_step_stopped :: proc(user: rawptr) -> bool {
	work := (^Ees_Reply_Work)(user)
	return time.tick_since(work.started) >= 5 * time.Minute || hookintake.stop_requested()
}

@(private)
ees_reply_steps :: proc(job: ^Ees_Reply_Run, custody: ^rh.Inbound_Custody) -> rh.Inbound_Status {
	view, held := catalog.inbound_view(job.selection)
	if !held do return .Conflict
	graph := view.graph
	work := Ees_Reply_Work{time.tick_now()}
	input := job.binding.input
	next := 0
	// Only one preceding output survives its step's scratch arena. SQLite
	// owns all completed step records before the next step can run.
	buffers: virtual.Arena
	if virtual.arena_init_growing(&buffers) != nil do return .Denied
	defer virtual.arena_destroy(&buffers)
	a := virtual.arena_allocator(&buffers)
	outputs: [2][]u8
	for index in 0 ..< graph.reachable {
		if ees_reply_step_stopped(&work) || !ees_reply_current(job, job.binding) do return .Denied
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do return .Denied
		defer virtual.arena_destroy(&scratch)
		step_allocator := virtual.arena_allocator(&scratch)
		step := graph.steps[next]
		node := graph.nodes[step.node]
		current, parsed := task.json_parse(input, step_allocator)
		if !parsed || current.kind != .Object do return .Denied
		if next == graph.reply_step {
			reply: [task.INBOUND_MAX_REPLY_BYTES]u8
			text, rendered := task.inbound_reply_text(node.text_template, current, reply[:])
			if !rendered do return .Denied
			return rh.inbound_send(custody, job.binding, {step.id,node.id,input,text},
				{job,ees_reply_current,ees_reply_send_once,ees_reply_now}, ees_reply_now())
		}

		slot := index % len(outputs)
		if outputs[slot] == nil {
			bytes, allocation := make([]u8, rh.INBOUND_VALUE_LIMIT, a)
			if allocation != nil do return .Denied
			outputs[slot] = bytes
		}
		out, computed := ees_reply_data(node, current, {&work,ees_reply_step_stopped}, outputs[slot], step_allocator)
		if !computed do return .Denied
		next = step.next
		status := rh.inbound_record(custody, job.binding, {step.id,node.id,input,out}, graph.steps[next].id, ees_reply_now())
		if status != .Committed do return status
		input = out
	}
	return .Conflict
}

@(private)
ees_reply_data :: proc(node: task.Inbound_Node, input: task.Json, stop: ds.Stop, buffer: []u8, a: mem.Allocator) -> (value: string, ok: bool) {
	keys, err := make([dynamic]string, len(input.keys), a)
	if err != nil do return "", false
	items, values_err := make([dynamic]task.Json, len(input.items), a)
	if values_err != nil do return "", false
	copy(keys[:], input.keys)
	copy(items[:], input.items)
	variables := task.Variables{keys, items}
	output: task.Json
	#partial switch node.kind {
	case .Compose:
		output = task.compose(node.data.payload, &variables, a) or_return
	case .Data:
		evaluated := task.evaluate_data(node.data, &variables, stop, a, a) or_return
		output = evaluated.value
	case:
		return "", false
	}
	remaining := ds.MAX_NODES
	if output.kind != .Object || !ees_reply_data_shape(output, &remaining, 0, stop) do return "", false
	builder := strings.builder_from_bytes(buffer)
	if !task.json_write(&builder, output, false, a) do return "", false
	return strings.to_string(builder), true
}

@(private)
ees_reply_data_shape :: proc(value: task.Json, remaining: ^int, depth: int, stop: ds.Stop) -> bool {
	if remaining^ <= 0 || depth > ds.MAX_PARSE_DEPTH ||
	   (remaining^ % 1024 == 0 && stop.check(stop.ctx)) {return false}
	remaining^ -= 1
	for item in value.items {
		if !ees_reply_data_shape(item, remaining, depth + 1, stop) do return false
	}
	return true
}

// Transport may invoke this on its guard thread. It reads immutable owner
// state while the owner waits in reply, and never mutates the control frame.
@(private)
Ees_Reply_Send_Check :: struct {
	job: ^Ees_Reply_Run,
	watch_stdin: bool,
}

@(private)
ees_reply_cancelled :: proc(user: rawptr) -> bool {
	check := (^Ees_Reply_Send_Check)(user)
	job := check.job
	offer := job.head.run.source_offer
	host, reader := offer.host, offer.reader
	if hookintake.stop_requested() do return true
	if check.watch_stdin {
		control := posix.pollfd{fd = posix.FD(0), events = {.IN}}
		polled := posix.poll(&control, 1, 0)
		if polled < 0 || (polled > 0 && (.IN in control.revents || .ERR in control.revents || .NVAL in control.revents)) do return true
	}
	return !ees_source_authority_names(host) || !ees_remote_reply_named(host) ||
		!ees_reply_witness_current(job) || !rh.inbound_events_current(host.config.root, host.config.root_fd) ||
		!ees_remote_catalog_current(&reader.remote.catalog_files) || rh.inbound_events_fd(job.store) < 0
}

@(private)
ees_reply_send_once :: proc(user: rawptr, ticket: rh.Inbound_Ticket) -> rh.Inbound_Completion {
	ees_reply_test_cut("fenced")
	job := (^Ees_Reply_Run)(user)
	out := rh.Inbound_Completion{ticket.session, ticket.attempt, ticket.generation, .Unknown}
	origin := job.head.origin
	if ticket.binding != job.binding || ticket.generation <= 0 do return out
	values, admitted := ees_remote_reply_credentials(job.head.run, origin)
	if !admitted || len(values) != 1 || len(origin.descriptor.names) != 1 ||
	   values[0].name != origin.descriptor.names[0] {return out}

	when EES_REPLY_TEST_CUTS {
		fixture: Ees_Reply_Test_Transport
		if !ees_reply_test_transport_open(&fixture) do return out
		defer ees_reply_test_transport_close(&fixture)
		return ees_reply_exchange(job, ticket, values[0].value, &fixture.setup)
	} else {
		return ees_reply_exchange(job, ticket, values[0].value, nil)
	}
}

@(private)
ees_reply_exchange :: proc(job: ^Ees_Reply_Run, ticket: rh.Inbound_Ticket, token: string, setup: ^transport.Test_Setup) -> rh.Inbound_Completion {
	out := rh.Inbound_Completion{ticket.session, ticket.attempt, ticket.generation, .Unknown}
	origin := job.head.origin
	client: chat.Client
	if !ees_chat_open(&client, origin.descriptor, origin.ticket.binding, token, context.allocator, setup) do return out
	defer chat.close(&client)
	offer := job.head.run.source_offer
	check := Ees_Reply_Send_Check{job, offer.host.input != nil && offer.host.input.active}
	// lifetime: job, source offer, client and check live through the synchronous
	// connector call, which joins the transport guard before it returns.
	effect := origin.ticket
	attempt := ticket.attempt
	digest := evs.digest_bytes(attempt.value[:])
	effect.attempt = 0
	for byte in digest[:8] {
		effect.attempt = effect.attempt << 8 | u64(byte)
	}
	effect.attempt = max(effect.attempt, 1)
	reply := chat.reply(&client, {effect, origin.route, ticket.text, ees_reply_cancelled, &check})
	ees_reply_test_cut("response")
	if reply.ticket != effect do return out
	#partial switch reply.outcome {
	case .Confirmed: out.observation = .Confirmed
	case .Rejected:
		if !ees_reply_cancelled(&check) do out.observation = .Refused
	}
	return out
}
