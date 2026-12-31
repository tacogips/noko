#+build darwin
package main

import "base:runtime"
import "core:mem"
import chat "../../connectors/eventchat"
import mx "../../connectors/matrix"
import transport "../../connectors/transport"
import evs "../../eventsserve"

EES_CHAT_HELP :: chat.HELP

@(init)
@(private = "file")
ees_chat_register :: proc "contextless" () {
	context = runtime.default_context()
	driver := Ees_Remote_Driver{
		open = ees_chat_reader_open, exchange = chat.exchange, close = ees_chat_client_close,
	}
	ees_remote_register(.Telegram_Updates, driver)
	ees_remote_register(.Discord_Messages, driver)
	ees_remote_register(.Slack_History, driver)
	driver.exchange = mx.event_exchange
	ees_remote_register(.Matrix_Sync, driver)
}

when ODIN_TEST {
	// Native read and reply paths share the loopback TLS opener.
	// No shipped command or control frame can select it.
	ees_chat_test_open: proc(^chat.Client, evs.Remote_Descriptor, evs.Digest, string, mem.Allocator) -> bool
}

@(private)
ees_chat_open :: proc(client: ^chat.Client, desc: evs.Remote_Descriptor, binding: evs.Digest,
                      token: string, a: mem.Allocator, setup: ^transport.Test_Setup = nil) -> bool {
	when ODIN_TEST {
		if setup == nil && ees_chat_test_open != nil do return ees_chat_test_open(client, desc, binding, token, a)
	}
	return chat.open(client, desc, binding, token, a, setup)
}

@(private = "file")
ees_chat_client_open :: proc(desc: evs.Remote_Descriptor, binding: evs.Digest, values: []evs.Remote_Value,
                            a: mem.Allocator) -> (^chat.Client, bool) {
	if len(desc.names) != 1 || len(values) != 1 || values[0].name != desc.names[0] do return nil, false
	client, err := new(chat.Client, a)
	if err != nil do return nil, false
	if !ees_chat_open(client, desc, binding, values[0].value, a) {
		free(client, a)
		return nil, false
	}
	return client, true
}

@(private = "file")
ees_chat_reader_open :: proc(_: rawptr, host: ^Ees_Sources, reader: ^Ees_Reader, _: mem.Allocator) -> (rawptr, bool) {
	r := &reader.remote
	// lifetime: the source owner keeps the descriptor stable until it has
	// joined the reader worker and called close. The client copies the secret.
	client, ok := ees_chat_client_open(r.descriptor, reader.store.binding, r.credentials[:r.secret_count], host.allocator)
	return client, ok
}

@(private = "file")
ees_chat_client_close :: proc(state: rawptr) -> bool {
	ees_chat_close((^chat.Client)(state))
	return true
}

// Call on the owner thread after checking the independent reply grant.
// The result owns a separate secret. Its descriptor borrows the source owner
// through close. Join any effect task before close or source teardown.
// The caller supplies a thread-safe reclaiming allocator and must commit its
// exact send fence before invoking chat.reply with that attempt and cancellation.
ees_chat_reply_open :: proc(run: ^Ees_Run, origin: Ees_Remote_Origin, a: mem.Allocator) -> (^chat.Client, bool) {
	values, ok := ees_remote_reply_credentials(run, origin)
	if !ok do return nil, false
	descriptor := run.source_offer.reader.remote.descriptor
	return ees_chat_client_open(descriptor, origin.ticket.binding, values, a)
}

// The source owner closes reader clients after joining. The reply owner closes
// the client it acquired, after joining any effect task that borrows it.
ees_chat_close :: proc(client: ^chat.Client) {
	if client == nil do return
	a := client.allocator
	chat.close(client)
	free(client, a)
}
