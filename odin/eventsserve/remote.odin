package eventsserve

import "base:runtime"

Source_Mode :: enum u8 { Recording, Watch, Remote }

Remote_Operation :: enum u8 {
	None, Telegram_Updates, Discord_Messages, Slack_History, Matrix_Sync, Relay_Stream, Relay_Verify,
}

REMOTE_OPERATIONS := [Remote_Operation]string{
	.None = "",
	.Telegram_Updates = "getUpdates",
	.Discord_Messages = "channel.messages",
	.Slack_History = "conversations.history",
	.Matrix_Sync = "sync",
	.Relay_Stream = "relay.stream",
	.Relay_Verify = "relay.verify",
}

Remote_Descriptor :: struct {
	binding: Source_Binding,
	operation: Remote_Operation,
	channels, names: []string,
	fetch_uuid, scope, frame_authority, registration_sha256: string,
}

Remote_Position :: struct {
	batch: i64,
	token: string,
}

Remote_Route :: struct {
	channel, message_id: string,
}

Remote_Event :: struct {
	envelope: string,
	route: Remote_Route,
}

Remote_Ticket :: struct {
	binding: Digest,
	generation, attempt: u64,
	predecessor: Remote_Position,
}

Remote_Result :: enum u8 { None, Idle, Page, Continue, Denied, Transient, Invalid, Unknown }

Remote_Observation :: struct {
	ticket: Remote_Ticket,
	result: Remote_Result,
	token: string,
	events: []Remote_Event,
	delay_ms: int,
}

Remote_Value :: struct {
	name, value: string,
}

// A request borrows immutable admission data until the exchange returns.
// Return all observations in allocator, including strings and route fields.
Remote_Request :: struct {
	ticket: Remote_Ticket,
	descriptor: Remote_Descriptor,
	credentials: []Remote_Value,
	now: i64,
	state: rawptr,
	allocator: runtime.Allocator,
	cancelled: proc(rawptr) -> bool,
	cancel_user: rawptr,
}
