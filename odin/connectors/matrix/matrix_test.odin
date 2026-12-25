#+test
package connector_matrix

// Rows are synthetic. Expected texts come from docs/migration/noko-matrix.md.

import "core:mem"
import "core:strings"
import "core:testing"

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
	config := fixture_config(t)
	defer config_destroy(&config)
	url, ok := send_url(&config, "a/b c")
	testing.expect(t, ok)
	testing.expect_value(t, url, "https://matrix.example.test/base/_matrix/client/v3/rooms/%21r%3Ax/send/m.room.message/a%2Fb%20c")
	_, empty := send_url(&config, "")
	testing.expect(t, !empty)
	_, control := send_url(&config, "a\nb")
	testing.expect(t, !control)
	long := strings.repeat("a", 513, context.temp_allocator)
	_, too_long := send_url(&config, long)
	testing.expect(t, !too_long)
	with_since, fine := sync_url(&config, "s1_2/3", 25000)
	testing.expect(t, fine)
	testing.expect(t, strings.has_prefix(with_since, "https://matrix.example.test/base/_matrix/client/v3/sync?timeout=25000&filter="))
	testing.expect(t, strings.has_suffix(with_since, "&since=s1_2%2F3"))
	// A position may be longer than an id.
	position := strings.repeat("p", MAX_POSITION, context.temp_allocator)
	_, long_fine := sync_url(&config, position, 0)
	testing.expect(t, long_fine)
	_, too_far := sync_url(&config, strings.concatenate({position, "p"}, context.temp_allocator), 0)
	testing.expect(t, !too_far)
	testing.expect_value(t, send_body("", "a \"b\"\n\x01"), `{"body":"a \"b\"\n\u0001","msgtype":"m.notice"}`)
	testing.expect_value(t, send_body("$root", "x"), `{"body":"x","msgtype":"m.notice","m.relates_to":{"event_id":"$root","rel_type":"m.thread"}}`)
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
	url, ok := sync_url(&config, "", 0)
	testing.expect(t, ok)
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
