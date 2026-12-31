// Offline fixture composition. Only this test driver can supply a test grant.
package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:sync"
import evs "../../../odin/eventsserve"
import chat "../../../odin/connectors/eventchat"
import mx "../../../odin/connectors/matrix"
import transport "../../../odin/connectors/transport"

Step :: struct {
	action: string,
	prior: string,
	batch: i64,
	generation: u64,
	cancel: bool,
	cancel_on_dial: bool,
	channel, message, text: string,
}

Fixture :: struct {
	adapter, endpoint, channel, bot, token, ca: string,
	channels: []string,
	ignore_bots, ignore_self, require_mention: bool,
	port: u16,
	steps: []Step,
}

Result :: struct {
	kind, token: string,
	events: []evs.Remote_Event,
	delay_ms: int,
}

fail :: proc(message: string) -> ! {
	fmt.eprintln(message)
	os.exit(2)
}

Cancel_Fixture :: struct {
	flag: u32, // store from the dial callback, load from the socket guard
	on_dial: bool,
}

cancelled :: proc(data: rawptr) -> bool {
	return sync.atomic_load(&(^Cancel_Fixture)(data).flag) != 0
}

main :: proc() {
	if len(os.args) != 2 do fail("usage: driver FIXTURE")
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil do fail("fixture memory")
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	bytes, input_err := os.read_entire_file(os.args[1], a)
	if input_err != nil do fail("fixture input")
	f: Fixture
	if json.unmarshal(bytes, &f, allocator = a) != nil do fail("fixture JSON")
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	pem, pem_err := os.read_entire_file(f.ca, a)
	if pem_err != nil || cert_store.append_pem(&roots, pem) != nil do fail("fixture CA")
	grants := [1]transport.Test_Grant{{"api.fixture.test", {127, 0, 0, 1}, f.port, false}}
	// Refuse DNS even if a regression builds a target outside the fixture grant.
	cancellation: Cancel_Fixture
	setup := transport.Test_Setup{
		grants = grants[:], roots = &roots, ctx = &cancellation,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int { return 0 },
		dialed = proc(data: rawptr, _: transport.Address, _: u16) {
			state := (^Cancel_Fixture)(data)
			if state.on_dial do sync.atomic_store(&state.flag, 1)
		},
	}
	if f.endpoint == "" do f.endpoint = "https://api.fixture.test"
	adapter := evs.source_adapter(f.adapter)
	operation: evs.Remote_Operation
	#partial switch adapter {
	case .Telegram: operation = .Telegram_Updates
	case .Discord: operation = .Discord_Messages
	case .Slack: operation = .Slack_History
	case .Matrix: operation = .Matrix_Sync
	case: fail("unknown fixture adapter")
	}
	desc := evs.Remote_Descriptor{
		operation = operation, channels = f.channels,
		binding = {
			id = "src", account = "account", adapter = adapter, endpoint = f.endpoint, channel = f.channel,
			bot = f.bot, ignore_bots = f.ignore_bots, ignore_self = f.ignore_self, require_mention = f.require_mention,
		},
	}
	binding := evs.digest_fields({"fixture", f.adapter})
	c: chat.Client
	if !chat.open(&c, desc, binding, f.token, context.allocator, &setup) {
		fmt.println("refused")
		return
	}
	defer chat.close(&c)
	for entry, i in f.steps {
		step := entry
		cancellation.on_dial = step.cancel_on_dial
		sync.atomic_store(&cancellation.flag, u32(step.cancel))
		if step.generation == 0 do step.generation = 1
		ticket := evs.Remote_Ticket{
			binding = binding, attempt = u64(i + 1), generation = step.generation,
			predecessor = {step.batch, step.prior},
		}
		if step.action == "reopen" {
			chat.close(&c)
			if !chat.open(&c, desc, binding, f.token, context.allocator, &setup) do fail("reopen")
			continue
		}
		result: Result
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do fail("request memory")
		defer virtual.arena_destroy(&scratch)
		request_alloc := virtual.arena_allocator(&scratch)
		switch step.action {
		case "reply":
			answer := chat.reply(&c, {ticket, {step.channel, step.message}, step.text, cancelled, &cancellation})
			if answer.ticket != ticket do fail("reply ticket mismatch")
			result.kind = fmt.aprintf("%v", answer.outcome, allocator = request_alloc)
		case "fetch":
			request := evs.Remote_Request{
				ticket = ticket, descriptor = desc, now = 1_700_000_000, state = &c, allocator = request_alloc,
				cancelled = cancelled, cancel_user = &cancellation,
			}
			answer := mx.event_exchange(nil, request) if adapter == .Matrix else chat.exchange(nil, request)
			if answer.ticket != ticket do fail("observation ticket mismatch")
			result = {fmt.aprintf("%v", answer.result, allocator = request_alloc), answer.token, answer.events, answer.delay_ms}
		case:
			fail("unknown fixture step")
		}
		line, err := json.marshal(result, allocator = request_alloc)
		if err != nil do fail("output JSON")
		os.write_string(os.stdout, string(line))
		os.write_string(os.stdout, "\n")
	}
}
