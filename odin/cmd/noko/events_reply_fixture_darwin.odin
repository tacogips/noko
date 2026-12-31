#+build darwin
package main

import "core:crypto/cert_store"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:testing"
import chat "../../connectors/eventchat"
import transport "../../connectors/transport"
import evs "../../eventsserve"

// Keep imports visible to vet when the fixture declarations are excluded.
@(private)
ees_reply_fixture_imports :: proc() {
	_ = cert_store.init
	_ = size_of(mem.Allocator)
	_ = os.exit
	_, _ = strconv.parse_u64("")
	_ = size_of(testing.T)
	_ = size_of(chat.Client)
	_ = size_of(transport.Test_Setup)
	_ = size_of(evs.Remote_Request)
}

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

	Reply_Test_Reader :: struct {
		transport: Ees_Reply_Test_Transport,
		client: chat.Client,
	}

	reply_test_reader_open :: proc(_: rawptr, _: ^Ees_Sources, reader: ^Ees_Reader, _: mem.Allocator) -> (rawptr, bool) {
		state, err := new(Reply_Test_Reader)
		if err != nil do return nil, false
		if !ees_reply_test_transport_open(&state.transport) {
			free(state)
			return nil, false
		}
		r := &reader.remote
		if r.secret_count != 1 || !chat.open(&state.client, r.descriptor, reader.store.binding,
			r.credentials[0].value, context.allocator, &state.transport.setup) {
			ees_reply_test_transport_close(&state.transport)
			free(state)
			return nil, false
		}
		return state, true
	}

	reply_test_reader_close :: proc(user: rawptr) -> bool {
		state := (^Reply_Test_Reader)(user)
		chat.close(&state.client)
		ees_reply_test_transport_close(&state.transport)
		free(state)
		return true
	}

	reply_test_reader_exchange :: proc(_: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation {
		state := (^Reply_Test_Reader)(request.state)
		call := request
		call.state = &state.client
		return chat.exchange(nil, call)
	}

	// Selected by the process harness with a private HOME and TLS fixture.
	@(test)
	events_reply_process_fixture :: proc(t: ^testing.T) {
		mode := ees_env("NOKO_REPLY_TEST_MODE")
		if mode == "" do return
		preview := mode == "preview" || mode == "preview-refused"
		refused := mode == "refused" || mode == "preview-refused"
		if !testing.expect(t, mode == "serve" || preview || refused) do return
		drivers: Ees_Remote_Drivers
		driver := Ees_Remote_Driver{open = reply_test_reader_open, close = reply_test_reader_close, exchange = reply_test_reader_exchange}
		drivers[.Telegram_Updates] = driver
		drivers[.Discord_Messages] = driver
		drivers[.Slack_History] = driver
		argv := [?]string{"serve", "--source-grants", "--remote-sources", "--chat-replies", "--runtime-environment-channel", "stdin", "--limit", "1", "--dry-run"}
		args := argv[:] if preview else argv[:len(argv)-1]
		expect := 1 if refused else 0
		testing.expect_value(t, ees_command(args, drivers), expect)
	}
}
