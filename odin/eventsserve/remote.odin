package eventsserve

import "base:runtime"
import "core:strings"
import "core:strconv"
import "core:slice"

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
	evidence: []u8, // private relay handoff evidence, never workflow input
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

remote_token :: proc(s: string) -> bool {
	return s != "" && len(s) <= MAX_SOURCE_TOKEN && strings.index_byte(s, 0) < 0
}

remote_identifier :: proc(s: string) -> bool {
	if s == "" || len(s) > 128 do return false
	for c in transmute([]u8)s {
		if !remote_alphanumeric(c) && c != '.' && c != '-' && c != '_' do return false
	}
	return true
}

@(private)
remote_alphanumeric :: proc(c: byte) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

remote_decimal :: proc(s: string) -> (u64, bool) {
	if s == "" || (len(s) > 1 && s[0] == '0') do return 0, false
	for c in transmute([]u8)s {
		if c < '0' || c > '9' do return 0, false
	}
	return strconv.parse_u64(s, 10)
}

remote_signed_decimal :: proc(s: string) -> bool {
	if strings.has_prefix(s, "-") && s != "-0" {
		n := remote_decimal(s[1:]) or_return
		return n <= u64(max(i64)) + 1
	}
	n := remote_decimal(s) or_return
	return n <= u64(max(i64))
}

remote_telegram_principal :: proc(token: string) -> (principal: string, ok: bool) {
	colon := strings.index_byte(token, ':')
	if colon <= 0 || colon == len(token) - 1 do return "", false
	bot := token[:colon]
	number := remote_decimal(bot) or_return
	if number == 0 do return "", false
	for c in transmute([]u8)token[colon+1:] {
		if !remote_alphanumeric(c) && c != '_' && c != '-' do return "", false
	}
	return bot, true
}

// Only canonical HTTPS DNS names and fixed, unescaped path components.
// The transport must independently verify the exact host at resolution and dial.
remote_endpoint :: proc(endpoint: string, origin_only: bool) -> bool {
	if len(endpoint) > 1024 || !strings.has_prefix(endpoint, "https://") do return false
	rest := endpoint[len("https://"):]
	host, path := rest, ""
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		host, path = rest[:slash], rest[slash+1:]
		if origin_only || !source_relative(path) do return false
		for c in transmute([]u8)path {
			if !remote_alphanumeric(c) && c != '-' && c != '_' && c != '.' && c != '~' && c != '/' do return false
		}
	}
	if len(host) > 253 || strings.index_byte(host, '.') < 0 || strings.has_suffix(host, ".") do return false
	labels := host
	alphabetic := false
	for label in strings.split_iterator(&labels, ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' do return false
		for c in transmute([]u8)label {
			if c >= 'a' && c <= 'z' {
				alphabetic = true
			} else if (c < '0' || c > '9') && c != '-' {
				return false
			}
		}
	}
	return alphabetic
}

remote_frame_authority :: proc(text: string) -> bool {
	if len(text) < 9 || len(text) > 21 do return false
	colon := strings.index_byte(text, ':')
	if colon <= 0 do return false
	port := remote_decimal(text[colon + 1:]) or_return
	if port == 0 || port > 65535 do return false
	host := text[:colon]
	if strings.has_suffix(host, ".") do return false
	count := 0
	for octet in strings.split_iterator(&host, ".") {
		value := remote_decimal(octet) or_return
		if value > 255 do return false
		count += 1
	}
	return count == 4
}

remote_digest_string :: proc(text: string) -> bool {
	if len(text) != 64 do return false
	for c in transmute([]u8)text {
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') do return false
	}
	return true
}

remote_has_channel :: proc(descriptor: Remote_Descriptor, channel: string) -> bool {
	for allowed in descriptor.channels {
		if allowed == channel do return true
	}
	return false
}

// Decodes a closed v2 remote row after the common source/adapter/config checks.
// All returned strings borrow the two documents. channels owns an arena slice.
remote_grant :: proc(d: ^Doc, row: int, config: ^Doc, source: int, b: Source_Binding,
	names: []string, a: runtime.Allocator) -> (out: Remote_Descriptor, ok: bool) {
	op := source_text(d, row, "operation")
	r := Remote_Descriptor{binding = b, names = names}
	r.binding.account = source_text(d, row, "account")
	r.binding.endpoint = source_text(d, row, "endpoint")
	if !remote_token(r.binding.account) do return {}, false
	for text, value in REMOTE_OPERATIONS {
		if text != "" && op == text do r.operation = value
	}
	relay := b.adapter == .Webhooky
	if !remote_endpoint(r.binding.endpoint, relay) do return {}, false
	array := member_of_kind(d, row, "channels", .Array) or_return
	count := d.nodes[array].count
	if d.nodes[row].kind != .Object || count > MAX_SOURCE_MESSAGES ||
	   d.nodes[row].count != (10 if r.operation == .Relay_Verify else 7) {
		return {}, false
	}
	if relay {
		if count != 0 || (r.operation != .Relay_Stream && r.operation != .Relay_Verify) ||
		   !source_bool(config, source, "network") || len(names) != 3 {
			return {}, false
		}
		for name in ([]string{"WEBHOOKY_BASE_URL", "WEBHOOKY_API_KEY", "WEBHOOKY_API_SECRET"}) {
			if !slice.contains(names, name) do return {}, false
		}
		for pair in ([][2]string{{"plugin", "webhooky"}, {"hook", "relay"}}) {
			if _, specified := member(config, source, pair[0]); specified &&
			   source_text(config, source, pair[0]) != pair[1] {
				return {}, false
			}
		}
		_, snake := member(config, source, "fetch_uuid")
		_, camel := member(config, source, "fetchUuid")
		if snake == camel do return {}, false
		r.fetch_uuid = source_text(config, source, "fetch_uuid" if snake else "fetchUuid")
		if !remote_identifier(r.fetch_uuid) || strings.index_byte(r.fetch_uuid, '.') >= 0 do return {}, false
		if r.operation == .Relay_Verify {
			r.scope = source_text(d, row, "scope")
			r.frame_authority = source_text(d, row, "frame_authority")
			r.registration_sha256 = source_text(d, row, "registration_sha256")
			if !remote_identifier(r.scope) || !remote_frame_authority(r.frame_authority) ||
			   !remote_digest_string(r.registration_sha256) {
				return {}, false
			}
		}
		return r, true
	}
	expected := #partial [Source_Adapter]Remote_Operation{
		.Telegram = .Telegram_Updates, .Discord = .Discord_Messages, .Slack = .Slack_History, .Matrix = .Matrix_Sync,
	}
	if r.operation == .None || r.operation != expected[b.adapter] || count == 0 ||
	   r.binding.endpoint != b.endpoint || len(names) != 1 || !remote_identifier(names[0]) {
		return {}, false
	}
	channels, err := make([]string, count, a)
	if err != nil do return {}, false
	i := 0
	for at := d.nodes[array].first; at != 0; at = d.nodes[at].sibling {
		channel := d.nodes[at].text
		if d.nodes[at].kind != .String || !remote_token(channel) || slice.contains(channels[:i], channel) do return {}, false
		#partial switch b.adapter {
		case .Telegram:
			if !remote_signed_decimal(channel) || channel == "0" do return {}, false
		case .Matrix:
			if !strings.has_prefix(channel, "!") || strings.index_byte(channel, ':') < 2 do return {}, false
		case .Discord:
			number := remote_decimal(channel) or_return
			if number == 0 do return {}, false
		case .Slack:
			if !remote_identifier(channel) do return {}, false
		}
		channels[i] = channel
		i += 1
	}
	if (b.adapter == .Discord || b.adapter == .Slack) && (count != 1 || channels[0] != b.channel) do return {}, false
	if b.adapter == .Discord && (b.ignore_self || b.require_mention) {
		bot := remote_decimal(b.bot) or_return
		if bot == 0 do return {}, false
	}
	slice.sort(channels)
	r.channels = channels
	return r, true
}

// Exact comparison for decimal Slack timestamps with up to 4096-byte tokens.
remote_slack_compare :: proc(a, b: string) -> (order: int, ok: bool) {
	whole: [2]u64
	fraction: [2]string
	for text, i in ([2]string{a, b}) {
		dot := strings.index_byte(text, '.')
		if dot <= 0 || dot == len(text)-1 || !remote_token(text) do return
		whole[i] = remote_decimal(text[:dot]) or_return
		fraction[i] = text[dot+1:]
		for c in transmute([]u8)fraction[i] {
			if c < '0' || c > '9' do return
		}
	}
	if whole[0] < whole[1] do return -1, true
	if whole[0] > whole[1] do return 1, true
	for i in 0 ..< max(len(fraction[0]), len(fraction[1])) {
		x := fraction[0][i] if i < len(fraction[0]) else '0'
		y := fraction[1][i] if i < len(fraction[1]) else '0'
		if x < y do return -1, true
		if x > y do return 1, true
	}
	return 0, true
}

remote_position_valid :: proc(op: Remote_Operation, p: Remote_Position, source := "") -> bool {
	if p.batch == 0 do return p.token == ""
	if p.batch < 0 || !remote_token(p.token) do return false
	#partial switch op {
	case .Telegram_Updates, .Discord_Messages:
		_, valid := remote_decimal(p.token)
		return valid
	case .Slack_History:
		_, valid := remote_slack_compare(p.token, p.token)
		return valid
	case .Relay_Stream, .Relay_Verify:
		// The native relay uses the settled event ID as its position.
		// Keep accepting the original bare-digest checkpoint format.
		if remote_digest_string(p.token) do return true
		separator := strings.last_index_byte(p.token, ':')
		return separator > 0 && (source == "" || p.token[:separator] == source) &&
			remote_digest_string(p.token[separator+1:])
	}
	return op == .Matrix_Sync
}

remote_advances :: proc(op: Remote_Operation, old, candidate: Remote_Position, source := "") -> bool {
	if !remote_position_valid(op, old, source) || !remote_position_valid(op, candidate, source) ||
	   candidate.batch <= old.batch || candidate.batch - old.batch != 1 {
		return false
	}
	if old.batch == 0 do return true
	#partial switch op {
	case .Telegram_Updates, .Discord_Messages:
		x := remote_decimal(old.token) or_return
		y := remote_decimal(candidate.token) or_return
		return y > x
	case .Slack_History:
		order := remote_slack_compare(old.token, candidate.token) or_return
		return order < 0
	}
	return old.token != candidate.token
}
