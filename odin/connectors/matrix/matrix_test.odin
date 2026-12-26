#+test
package connector_matrix

// Rows are synthetic. Expected texts come from docs/migration/noko-matrix.md.

import "core:mem"
import "core:strings"
import "core:testing"
import transport "../transport"

@(private = "file")
SECRET :: "synthetic-secret-41"

@(private = "file")
GOOD :: `{"matrix":{"homeserver":"https://Matrix.Example.Test:443/base/","roomId":"!r:x","accountId":"acc","localUserId":"@bot:x","accessTokenEnvironment":"NOKO_MATRIX_TOKEN","extra":1}}`

// A transport file whose matrix section has homeserver and more.
@(private = "file")
document :: proc(homeserver, more: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"matrix":{"homeserver":"`)
	strings.write_string(&b, homeserver)
	strings.write_string(&b, `",`)
	strings.write_string(&b, more)
	strings.write_string(&b, `}}`)
	return strings.to_string(b)
}

@(private = "file")
FIELDS :: `"accountId":"acc","localUserId":"@bot:x","roomId":"!r:x"`

@(private = "file")
expect_error :: proc(t: ^testing.T, text: string, want: Config_Error, loc := #caller_location) {
	config: Config
	got := config_parse(text, &config)
	defer config_destroy(&config)
	testing.expectf(t, got == want, "%s gave %v, want %v", text, got, want, loc = loc)
	if want != .None {
		testing.expect_value(t, config.base, "", loc = loc)
		testing.expect(t, !strings.contains(config_error_text(got), SECRET), loc = loc)
	}
}

// Fails every allocation after the first `left`.
@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
configuration_is_checked :: proc(t: ^testing.T) {
	config: Config
	testing.expect_value(t, config_parse(GOOD, &config), Config_Error.None)
	testing.expect_value(t, config.base, "https://matrix.example.test/base")
	testing.expect_value(t, config.host, "matrix.example.test")
	testing.expect_value(t, config.room, "!r:x")
	testing.expect_value(t, config.account, "acc")
	testing.expect_value(t, config.user, "@bot:x")
	testing.expect_value(t, config.token_environment, "NOKO_MATRIX_TOKEN")
	config_destroy(&config)
	config_destroy(&config)

	token := `,"accessTokenEnvironment":"T"`
	good := strings.concatenate({FIELDS, token}, context.temp_allocator)
	expect_error(t, "{", .Unreadable)
	expect_error(t, "[]", .Unreadable)
	expect_error(t, "{matrix:{}}", .Unreadable)
	expect_error(t, `{"wrike":{},"matrix":{}}`, .Wrike)
	expect_error(t, "{}", .Fields)
	for url in ([?]string {
		"http://matrix.example.test", "https://127.0.0.1", "https://localhost", "https://matrix.example.test:8443",
		"https://user@matrix.example.test", "https://matrix.example.test/?a=1", "https://matrix.example.test/#a",
		"https://matrix.example.test/%41", "https://matrix.example.test/a b", "https://[::1]", "https://",
		"https://" + SECRET,
	}) {
		expect_error(t, document(url, good), .Homeserver)
	}
	url := "https://matrix.example.test"
	expect_error(t, document(url, `"accountId":"acc","localUserId":"@bot:x","roomId":" "`), .Fields)
	expect_error(t, document(url, `"accountId":"a\u0001","localUserId":"@bot:x","roomId":"!r:x"`), .Fields)
	expect_error(t, document(url, `"localUserId":"@bot:x","roomId":"!r:x"`), .Fields)
	fixture := strings.concatenate({FIELDS, token, `,"fixtureAccessToken":"`, SECRET, `"`}, context.temp_allocator)
	expect_error(t, document(url, fixture), .Fixture_Token)
	expect_error(t, document(url, FIELDS), .Token_Source)
	for name in ([?]string{"", "1X", "A-B", SECRET}) {
		more := strings.concatenate({FIELDS, `,"accessTokenEnvironment":"`, name, `"`}, context.temp_allocator)
		expect_error(t, document(url, more), .Token_Source)
	}
	nulls := strings.concatenate({FIELDS, token, `,"fixtureAccessToken":null`}, context.temp_allocator)
	expect_error(t, document(url, nulls), .None)

	// Every allocation of the result may fail and nothing is left behind.
	published := false
	for count in 0 ..< 16 {
		failing := Failing{context.allocator, count}
		out: Config
		got := config_parse(GOOD, &out, {failing_proc, &failing})
		if got == .None {
			config_destroy(&out)
			published = true
			break
		}
		testing.expect_value(t, got, Config_Error.Memory)
		testing.expect_value(t, out.base, "")
	}
	testing.expect(t, published)
}

@(private = "file")
fixture_config :: proc(t: ^testing.T) -> (config: Config) {
	testing.expect_value(t, config_parse(GOOD, &config), Config_Error.None)
	return config
}

@(test)
urls_are_encoded :: proc(t: ^testing.T) {
	a_failed_build_sends_nothing_and_retries_the_same_bytes(t)
	config := fixture_config(t)
	defer config_destroy(&config)
	url, code := send_url_checked(&config, "a/b c")
	testing.expect_value(t, code, transport.Code.None)
	testing.expect_value(t, url, "https://matrix.example.test/base/_matrix/client/v3/rooms/%21r%3Ax/send/m.room.message/a%2Fb%20c")
	_, empty := send_url_checked(&config, "")
	testing.expect_value(t, empty, transport.Code.Invalid_Request)
	_, control := send_url_checked(&config, "a\nb")
	testing.expect_value(t, control, transport.Code.Invalid_Request)
	long := strings.repeat("a", 513, context.temp_allocator)
	_, too_long := send_url_checked(&config, long)
	testing.expect_value(t, too_long, transport.Code.Invalid_Request)
	with_since, fine := sync_url_checked(&config, "s1_2/3", 25000)
	testing.expect_value(t, fine, transport.Code.None)
	testing.expect(t, strings.has_prefix(with_since, "https://matrix.example.test/base/_matrix/client/v3/sync?timeout=25000&filter="))
	testing.expect(t, strings.has_suffix(with_since, "&since=s1_2%2F3"))
	// A position may be longer than an id.
	position := strings.repeat("p", MAX_POSITION, context.temp_allocator)
	_, long_fine := sync_url_checked(&config, position, 0)
	testing.expect_value(t, long_fine, transport.Code.None)
	_, too_far := sync_url_checked(&config, strings.concatenate({position, "p"}, context.temp_allocator), 0)
	testing.expect_value(t, too_far, transport.Code.Invalid_Request)
	plain, plain_built := send_body_checked("", "a \"b\"\n\x01")
	testing.expect(t, plain_built)
	testing.expect_value(t, plain, `{"body":"a \"b\"\n\u0001","msgtype":"m.notice"}`)
	threaded, threaded_built := send_body_checked("$root", "x")
	testing.expect(t, threaded_built)
	testing.expect_value(t, threaded, `{"body":"x","msgtype":"m.notice","m.relates_to":{"event_id":"$root","rel_type":"m.thread"}}`)
	original_forms_answer_as_before(t, &config)
	a_refused_growth_writes_nothing(t)
	a_value_borrowed_from_the_builder_survives_growth(t)
	a_position_must_fit_the_request_line(t, &config)
}

// "GET <target> HTTP/1.1\r\n" is one line of 8,192 bytes, so a target has at
// most 8,177. A position of length bytes and its encoded size encoded: "+"
// takes three bytes and "p" one.
@(private = "file")
position_of :: proc(encoded: int) -> string {
	plus := (encoded - MAX_POSITION) / 2 + 10
	return strings.concatenate({strings.repeat("+", plus, context.temp_allocator), strings.repeat("p", encoded - 3 * plus, context.temp_allocator)}, context.temp_allocator)
}

@(private = "file")
a_position_must_fit_the_request_line :: proc(t: ^testing.T, config: ^Config) {
	ORIGIN :: "https://matrix.example.test"
	room: [2]int // encoded position bytes that a wait of 0 and of 25000 ms leave
	for wait, i in ([]int{0, LONG_POLL_MS}) {
		bare, code := sync_url_checked(config, "", wait)
		testing.expect_value(t, code, transport.Code.None)
		room[i] = 8177 - (len(bare) - len(ORIGIN)) - len("&since=")
		position := position_of(room[i])
		testing.expect(t, len(position) < MAX_POSITION)
		full, fits := sync_url_checked(config, position, wait)
		testing.expect_value(t, fits, transport.Code.None)
		testing.expect_value(t, len(full) - len(ORIGIN), 8177)
		_, over := sync_url_checked(config, strings.concatenate({position, "p"}, context.temp_allocator), wait)
		testing.expect_value(t, over, transport.Code.Invalid_Request)
	}
	testing.expect_value(t, room[0] - room[1], 4) // the digits of the long poll

	memory := Once{backing = context.temp_allocator}
	wire := Wire{memory = &memory}
	// lifetime: memory and wire outlive the polls, which are synchronous.
	session := Session{config = config, client = &wire.client}
	// An unusable explicit position halts before anything is sent.
	_, unusable := poll_with(&session, position_of(room[1] + 1), LONG_POLL_MS, wire_perform)
	testing.expect(t, unusable.end == .Halt && unusable.code == .Invalid_Request && wire.calls == 0)
	Row :: struct {
		next: string,
		end:  Poll_End,
	}
	plus := strings.repeat("+", MAX_POSITION, context.temp_allocator)
	for wait in ([]int{0, LONG_POLL_MS}) {
		for row in ([]Row {
			{plus, .Retry},
			// Fits a request that does not wait, but not the long poll.
			{position_of(room[0]), .Retry},
			{position_of(room[1] + 1), .Retry},
			{position_of(room[1]), .Page},
		}) {
			wire.answer = strings.concatenate({`{"next_batch":"`, row.next, `","rooms":{"join":{"!r:x":{"timeline":{"events":[` +
				`{"type":"m.room.message","event_id":"$e","sender":"@a:x","content":{"body":"go"}}]}}}}}`}, context.temp_allocator)
			page, report := poll_with(&session, "s", wait, wire_perform)
			testing.expect_value(t, report.end, row.end)
			if row.end == .Page {
				testing.expect(t, page.next == row.next && len(page.events) == 1)
			} else {
				testing.expect(t, page.next == "" && len(page.events) == 0)
			}
		}
	}
}

// An allocator whose resize always moves to a new block and overwrites the old
// one. Every block is kept until mover_destroy, so a stale read sees the poison.
@(private = "file")
Mover :: struct {
	backing:      mem.Allocator,
	blocks:       [4][]u8,
	count, moves: int,
	refuse:       bool,
}

@(private = "file")
mover_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	m := (^Mover)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if m.refuse || m.count == len(m.blocks) {return nil, .Out_Of_Memory}
		block, failed := make([]u8, size, m.backing)
		if failed != nil {return nil, failed}
		if old_memory != nil {
			mem.copy(raw_data(block), old_memory, min(size, old_size))
			// An unreserved byte, so that a stale read is encoded unchanged.
			mem.set(old_memory, 'z', old_size)
			m.moves += 1
		}
		m.blocks[m.count] = block
		m.count += 1
		return block, nil
	case .Free:
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

@(private = "file")
mover_destroy :: proc(m: ^Mover) {
	for block in m.blocks[:m.count] {delete(block, m.backing)}
	m.count = 0
}

// encode of the builder's own text, or of a part of it, while the builder grows.
@(private = "file")
a_value_borrowed_from_the_builder_survives_growth :: proc(t: ^testing.T) {
	Row :: struct {
		from: int,
		want: string,
	}
	for row in ([2]Row{{0, "a/ba%2Fb"}, {1, "a/b%2Fb"}}) {
		memory := Mover{backing = context.allocator}
		defer mover_destroy(&memory)
		// lifetime: memory outlives b, whose blocks mover_destroy releases.
		b, failed := strings.builder_make_len_cap(0, 3, {mover_proc, &memory})
		if !testing.expect(t, failed == nil) {return}
		strings.write_string(&b, "a/b")
		memory.refuse = true
		testing.expect(t, !encode(&b, strings.to_string(b)[row.from:]))
		testing.expect_value(t, strings.to_string(b), "a/b")
		memory.refuse = false
		testing.expect(t, encode(&b, strings.to_string(b)[row.from:]))
		testing.expect_value(t, memory.moves, 1)
		testing.expect_value(t, strings.to_string(b), row.want)
	}
}

// The forms without a code: the same text, and false or empty on refusal.
@(private = "file")
original_forms_answer_as_before :: proc(t: ^testing.T, config: ^Config) {
	url, sendable := send_url(config, "a/b c")
	testing.expect(t, sendable)
	testing.expect_value(t, url, "https://matrix.example.test/base/_matrix/client/v3/rooms/%21r%3Ax/send/m.room.message/a%2Fb%20c")
	_, empty := send_url(config, "")
	testing.expect(t, !empty)
	since, fine := sync_url(config, "s1_2/3", 25000)
	testing.expect(t, fine && strings.has_suffix(since, "&since=s1_2%2F3"))
	_, negative := sync_url(config, "", -1)
	testing.expect(t, !negative)
	testing.expect_value(t, send_body("", "x"), `{"body":"x","msgtype":"m.notice"}`)
}

// encode reserves its whole addition first: a refusal leaves the prefix as it
// was, and the same call succeeds once the builder may grow.
@(private = "file")
a_refused_growth_writes_nothing :: proc(t: ^testing.T) {
	memory := Once{backing = context.allocator}
	// lifetime: memory outlives b, which is destroyed before this returns.
	b, failed := strings.builder_make_len_cap(0, 4, {once_proc, &memory})
	if !testing.expect(t, failed == nil) {return}
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "ab=")
	memory.fail_at = memory.count + 1
	// "x%20y" does not fit the one free byte.
	testing.expect(t, !encode(&b, "x y"))
	testing.expect_value(t, strings.to_string(b), "ab=")
	testing.expect_value(t, memory.count, memory.fail_at)
	testing.expect(t, encode(&b, "x y"))
	testing.expect_value(t, strings.to_string(b), "ab=x%20y")
	testing.expect(t, !encode(&b, "a\nb"))
	testing.expect_value(t, strings.to_string(b), "ab=x%20y")
}

@(private = "file")
decoded :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	digit :: proc(c: u8) -> u8 {return c - '0' if c <= '9' else c - 'A' + 10}
	for i := 0; i < len(text); i += 1 {
		if text[i] == '%' && i + 2 < len(text) {
			strings.write_byte(&b, digit(text[i + 1]) << 4 | digit(text[i + 2]))
			i += 2
			continue
		}
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

@(test)
filter_names_only_this_room :: proc(t: ^testing.T) {
	config := fixture_config(t)
	defer config_destroy(&config)
	url, code := sync_url_checked(&config, "", 0)
	testing.expect_value(t, code, transport.Code.None)
	testing.expect(t, !strings.contains(url, "since"))
	at := strings.index(url, "&filter=")
	if !testing.expect(t, at >= 0) {return}
	want := `{"account_data":{"types":[]},"presence":{"types":[]},"room":{"account_data":{"types":[]},"ephemeral":{"types":[]},"rooms":["!r:x"],"state":{"types":[]},"timeline":{"limit":50,"types":["m.room.message"]}}}`
	testing.expect_value(t, decoded(url[at + len("&filter="):]), want)
}

@(private = "file")
entry :: proc(id, sender, content: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"m.room.message","event_id":"`)
	strings.write_string(&b, id)
	strings.write_string(&b, `","sender":"`)
	strings.write_string(&b, sender)
	strings.write_string(&b, `","content":`)
	strings.write_string(&b, content)
	strings.write_string(&b, `}`)
	return strings.to_string(b)
}

@(private = "file")
page_of :: proc(room: string, entries: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"next_batch":"n1","rooms":{"join":{"`)
	strings.write_string(&b, room)
	strings.write_string(&b, `":{"timeline":{"limited":true,"events":[`)
	for item, i in entries {
		if i > 0 {strings.write_byte(&b, ',')}
		strings.write_string(&b, item)
	}
	strings.write_string(&b, `]}}}}}`)
	return strings.to_string(b)
}

@(test)
pages_keep_only_requests :: proc(t: ^testing.T) {
	entries := [?]string {
		entry("$one", "@ann:x", `{"msgtype":"m.text","body":"first"}`),
		entry("$own", "@bot:x", `{"msgtype":"m.text","body":"own"}`),
		entry("$notice", "@ann:x", `{"msgtype":"m.notice","body":"notice"}`),
		entry("$edit", "@ann:x", `{"msgtype":"m.text","body":"edit","m.relates_to":{"rel_type":"m.replace","event_id":"$one"}}`),
		entry("$blank", "@ann:x", `{"msgtype":"m.text","body":"  "}`),
		entry("$nul", "@ann:x", `{"msgtype":"m.text","body":"a\u0000b"}`),
		`{"type":"m.room.member","event_id":"$state","sender":"@ann:x","content":{"body":"x"}}`,
		entry("$thread", "@ann:x", `{"msgtype":"m.text","body":"second","m.relates_to":{"rel_type":"m.thread","event_id":"$one"}}`),
		entry("$reply", "@cee:x", `{"msgtype":"m.text","body":"third","m.relates_to":{"m.in_reply_to":{"event_id":"$one"}}}`),
	}
	text := page_of("!r:x", entries[:])
	page, ok := page_parse(transmute([]u8)text, "!r:x", "@bot:x")
	testing.expect(t, ok)
	testing.expect_value(t, page.next, "n1")
	testing.expect(t, page.limited)
	if !testing.expect_value(t, len(page.events), 3) {return}
	testing.expect_value(t, page.events[0], Event{"$one", "@ann:x", "", "first"})
	testing.expect_value(t, page.events[1], Event{"$thread", "@ann:x", "$one", "second"})
	testing.expect_value(t, page.events[2], Event{"$reply", "@cee:x", "", "third"})

	other, fine := page_parse(transmute([]u8)text, "!other:x", "@bot:x")
	testing.expect(t, fine)
	testing.expect_value(t, len(other.events), 0)
	bare := `{"next_batch":"n2"}`
	empty, read := page_parse(transmute([]u8)bare, "!r:x", "@bot:x")
	testing.expect(t, read)
	testing.expect_value(t, empty.next, "n2")
	testing.expect_value(t, len(empty.events), 0)
}

@(test)
long_bodies_are_cut_at_a_character :: proc(t: ^testing.T) {
	long := strings.repeat("あ", BODY_CHARACTERS + 1, context.temp_allocator)
	content := strings.concatenate({`{"msgtype":"m.text","body":"`, long, `"}`}, context.temp_allocator)
	text := page_of("!r:x", {entry("$long", "@ann:x", content)})
	page, ok := page_parse(transmute([]u8)text, "!r:x", "@bot:x")
	testing.expect(t, ok)
	if !testing.expect_value(t, len(page.events), 1) {return}
	// Three bytes per character.
	testing.expect_value(t, len(page.events[0].body), 3 * BODY_CHARACTERS)
}

@(test)
bad_pages_are_refused :: proc(t: ^testing.T) {
	malformed_members_refuse_the_page(t)
	position := strings.repeat("p", MAX_POSITION + 1, context.temp_allocator)
	long := strings.concatenate({`{"next_batch":"`, position, `"}`}, context.temp_allocator)
	for text in ([?]string{"", "{}", `{"next_batch":""}`, `{"next_batch":1}`, `[]`, `{"next_batch":"a"} x`, "{\"next_batch\":\"\xff\"}", long}) {
		_, ok := page_parse(transmute([]u8)text, "!r:x", "@bot:x")
		testing.expectf(t, !ok, "accepted %q", text[:min(len(text), 40)])
	}
}

@(test)
receipts_are_checked :: proc(t: ^testing.T) {
	good := `{"event_id":"$abc"}`
	id, ok := receipt_parse(transmute([]u8)good)
	testing.expect(t, ok)
	testing.expect_value(t, id, "$abc")
	long := strings.concatenate({`{"event_id":"$`, strings.repeat("a", 512, context.temp_allocator), `"}`}, context.temp_allocator)
	for text in ([?]string{"", "{}", `{"event_id":"$"}`, `{"event_id":"abc"}`, `{"event_id":"$a b"}`, `{"event_id":"$a\n"}`, `{"event_id":"$a\u00a0"}`, `{"event_id":7}`, long}) {
		_, fine := receipt_parse(transmute([]u8)text)
		testing.expectf(t, !fine, "accepted %q", text[:min(len(text), 40)])
	}
	testing.expect_value(t, retry_after_seconds("5"), i64(5))
	testing.expect_value(t, retry_after_seconds("999999999"), i64(999_999_999))
	for bad in ([?]string{"", "1000000000", "-1", "1.5", "Sun, 06 Nov 1994 08:49:37 GMT"}) {
		testing.expect_value(t, retry_after_seconds(bad), i64(-1))
	}
}

// A member of the wrong type is not an absent one: the page must be asked again.
@(private = "file")
malformed_members_refuse_the_page :: proc(t: ^testing.T) {
	for rest in ([?]string {
		`"rooms":[]`, `"rooms":null`, `"rooms":{"join":[]}`, `"rooms":{"join":null}`,
		`"rooms":{"join":{"!r:x":[]}}`, `"rooms":{"join":{"!r:x":null}}`,
		`"rooms":{"join":{"!r:x":{"timeline":"x"}}}`,
		`"rooms":{"join":{"!r:x":{"timeline":{"events":{}}}}}`,
		`"rooms":{"join":{"!r:x":{"timeline":{"events":null}}}}`,
		`"rooms":{"join":{"!r:x":{"timeline":{"limited":"true","events":[]}}}}`,
		`"rooms":{"join":{"!r:x":{"timeline":{"limited":1}}}}`,
	}) {
		text := strings.concatenate({`{"next_batch":"n",`, rest, `}`}, context.temp_allocator)
		_, ok := page_parse(transmute([]u8)text, "!r:x", "@bot:x")
		testing.expectf(t, !ok, "accepted %s", rest)
	}
	// Absent members, and anything under another room, are fine.
	for rest in ([?]string {
		`"rooms":{}`, `"rooms":{"join":{}}`, `"rooms":{"join":{"!r:x":{}}}`,
		`"rooms":{"join":{"!r:x":{"timeline":{}}}}`, `"rooms":{"join":{"!other:x":[]}}`,
		`"rooms":{"join":{"!r:x":{"timeline":{"limited":false}}}}`,
	}) {
		text := strings.concatenate({`{"next_batch":"n",`, rest, `}`}, context.temp_allocator)
		page, ok := page_parse(transmute([]u8)text, "!r:x", "@bot:x")
		testing.expectf(t, ok && page.next == "n" && len(page.events) == 0 && !page.limited, "refused %s", rest)
	}
}

// Fails exactly one allocation, the fail_at-th, and counts every one.
@(private = "file")
Once :: struct {
	backing:        mem.Allocator,
	count, fail_at: int,
}

@(private = "file")
once_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	o := (^Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		o.count += 1
		if o.count == o.fail_at {return nil, .Out_Of_Memory}
	}
	return o.backing.procedure(o.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// client comes first: the fake transport finds itself from the client pointer.
@(private = "file")
Wire :: struct {
	client:    transport.Client,
	memory:    ^Once,
	calls:     int,
	built:     int, // allocations made before the request went out
	url:       [2048]u8,
	url_len:   int,
	body:      [512]u8,
	body_len:  int,
	answer:    string,
}

@(private = "file")
wire_perform :: proc(c: ^transport.Client, r: transport.Request) -> (transport.Response, transport.Failure) {
	w := (^Wire)(rawptr(c))
	w.calls += 1
	w.built = w.memory.count
	w.url_len = copy(w.url[:], r.url)
	if body, has := r.body.([]u8); has {w.body_len = copy(w.body[:], body)}
	return {status = 200, body = transmute([]u8)w.answer}, {}
}

// Each build allocation fails once: nothing reaches the transport, and the next
// attempt sends the same bytes.
@(private = "file")
a_failed_build_sends_nothing_and_retries_the_same_bytes :: proc(t: ^testing.T) {
	config := fixture_config(t)
	defer config_destroy(&config)
	TXN :: "a/b c"
	THREAD :: `$t"x`
	TEXT :: "say \"hi\"\n\\ \x01 é"
	WANT_URL :: "https://matrix.example.test/base/_matrix/client/v3/rooms/%21r%3Ax/send/m.room.message/a%2Fb%20c"
	WANT_BODY :: `{"body":"say \"hi\"\n\\ \u0001 é","msgtype":"m.notice","m.relates_to":{"event_id":"$t\"x","rel_type":"m.thread"}}`
	backing := context.temp_allocator
	// The URL and the body are one allocation each.
	for fail_at in 1 ..= 2 {
		memory := Once{backing = backing, fail_at = fail_at}
		wire := Wire{memory = &memory, answer = `{"event_id":"$sent"}`}
		// lifetime: memory and wire outlive both sends, which are synchronous.
		session := Session{config = &config, client = &wire.client}
		context.temp_allocator = {once_proc, &memory}
		failed := send_with(&session, TXN, THREAD, TEXT, wire_perform)
		testing.expect(t, failed.outcome == .Retry && failed.code == .Memory && wire.calls == 0)
		memory.count, memory.fail_at = 0, 0
		sent := send_with(&session, TXN, THREAD, TEXT, wire_perform)
		context.temp_allocator = backing
		testing.expect(t, sent.outcome == .Sent && wire.calls == 1)
		testing.expect_value(t, wire.built, 2) // neither buffer ever grew
		testing.expect_value(t, string(wire.url[:wire.url_len]), WANT_URL)
		testing.expect_value(t, string(wire.body[:wire.body_len]), WANT_BODY)
	}
	// The filter and the URL of one sync.
	reference, code := sync_url_checked(&config, "s1_2/3", 0)
	testing.expect_value(t, code, transport.Code.None)
	for fail_at in 1 ..= 2 {
		memory := Once{backing = backing, fail_at = fail_at}
		wire := Wire{memory = &memory, answer = `{"next_batch":"n2"}`}
		// lifetime: memory and wire outlive both polls, which are synchronous.
		session := Session{config = &config, client = &wire.client}
		context.temp_allocator = {once_proc, &memory}
		_, failed := poll_with(&session, "s1_2/3", 0, wire_perform)
		testing.expect(t, failed.end == .Retry && failed.code == .Memory && wire.calls == 0)
		memory.count, memory.fail_at = 0, 0
		page, sent := poll_with(&session, "s1_2/3", 0, wire_perform)
		context.temp_allocator = backing
		testing.expect(t, sent.end == .Page && wire.calls == 1 && page.next == "n2")
		testing.expect_value(t, wire.built, 2)
		testing.expect_value(t, string(wire.url[:wire.url_len]), reference)
	}
}
