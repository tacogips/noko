#+test
package connector_gmailwrite

import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"

// A mail file of the given members, after from, to, subject and text. A member
// that is named again replaces the default.
@(private = "file")
file :: proc(members: map[string]string) -> []u8 {
	defaults := [?][2]string {
		{"from", `"sender@example.test"`},
		{"to", `["recipient@example.test"]`},
		{"subject", `"Hello"`},
		{"text", `"Text"`},
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '{')
	n := 0
	for pair in defaults {
		if pair[0] in members {continue}
		if n > 0 {strings.write_byte(&b, ',')}
		n += 1
		strings.write_string(&b, strings.concatenate({`"`, pair[0], `":`, pair[1]}, context.temp_allocator))
	}
	for key, value in members {
		if value == "" {continue} // leaves a default out
		if n > 0 {strings.write_byte(&b, ',')}
		n += 1
		strings.write_string(&b, strings.concatenate({`"`, key, `":`, value}, context.temp_allocator))
	}
	strings.write_byte(&b, '}')
	return b.buf[:]
}

@(test)
fields_are_strict :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	m, ok := mail_parse(file({}), true, a)
	testing.expect_value(t, ok.problem, Problem.None)
	testing.expect_value(t, m.from, "sender@example.test")
	testing.expect_value(t, len(m.to), 1)
	testing.expect_value(t, m.subject, "Hello")
	testing.expect_value(t, m.text, "Text")

	Case :: struct {
		key, value, detail: string,
	}
	cases := [?]Case {
		{"bcc", `["x@example.test"]`, "bcc"},
		{"html", `"<p>"`, "html"},
		{"from", ``, "from"},
		{"to", `[]`, "to"},
		{"to", `"x@example.test"`, "to"},
		{"cc", `"x"`, "cc"},
		{"text", `7`, "text"},
		{"text", ``, "text"},
		{"subject", ``, "subject"},
		{"inReplyTo", `"a b"`, "inReplyTo"},
		{"attachments", `[{"filename":"a","contentType":"text/plain","data":"","x":1}]`, "attachments"},
		{"attachments", `[{"filename":"a","contentType":"text/plain"}]`, "attachments"},
		{"attachments", `[{"filename":"a","contentType":"text/plain","data":"A"}]`, "attachments"},
	}
	for c in cases {
		members := make(map[string]string, context.temp_allocator)
		members[c.key] = c.value
		_, got := mail_parse(file(members), true, a)
		testing.expectf(t, got.problem == .Mail_Field && got.detail == c.detail, "%s %s: %v %s", c.key, c.value, got.problem, got.detail)
	}
	// Each element of to and cc is one mailbox.
	one := [?]string {
		`["a@x.test"]`,
		`["\"Doe, John\" <j@x.test>"]`,
		`["\"a \\\"b\\\", c\" <j@x.test>"]`,
		`["\"a,b\"@x.test"]`,
		`["=?UTF-8?B?5bGx?= <y@x.test>"]`,
		`["Doe (home, work) <j@x.test>"]`,
		`["山田, 太郎 <y@example.jp>"]`,
		`[" <j@x.test> "]`,
		`["j@[192.0.2.1]"]`,
		`["j@[IPv6:2001:db8::1]"]`,
		`["\"Doe, Jane\" <j@[IPv6:2001:db8::1]>"]`,
		`["\"a\"@[IPv6:::ffff:192.0.2.1] (office)"]`,
	}
	more := [?]string {
		`["a@x.test, b@x.test"]`,
		`["a@x.test,"]`,
		`["group: a@x.test;"]`,
		`[","]`,
		`[" "]`,
		`[""]`,
		`["a@x.test b@x.test"]`,
		`["<a@x.test> <b@x.test>"]`,
		`["Doe, John <j@x.test>"]`,
		`["a@x.test <c@x.test>"]`,
		`["\"open <j@x.test>"]`,
		`["<a@x.test"]`,
		`["a@x.test (open"]`,
		`["a@"]`,
		`["@x.test"]`,
		`["山田 <a@x.test,b>"]`,
		`["j@\"\""]`,
		`["j@\"x.test\""]`,
		`["j@x\"y\""]`,
		`["j@[]"]`,
		`["j@[x.test"]`,
		`["j@x.test]"]`,
		`["j@x[1]"]`,
		`["[j@x.test]"]`,
		`["[x]@x.test"]`,
		`["j@[[x]]"]`,
		`["j@[x]]"]`,
		`["j@[x,b@y.test]"]`,
		`["j@[x b@y.test]"]`,
		`["j@[192.0.2.1]x"]`,
		`["j@[192.0.2.1] b@x.test"]`,
		`["j@[192.0.2.1], b@x.test"]`,
		`["j@[192.0.2.1]@x.test"]`,
		`["<j@[192.0.2.1]> <b@x.test>"]`,
		`["j@[192.0.2.1] <b@x.test>"]`,
	}
	for key in ([]string{"to", "cc"}) {
		for value in one {
			members := make(map[string]string, context.temp_allocator)
			members[key] = value
			_, got := mail_parse(file(members), true, a)
			testing.expectf(t, got.problem == .None, "%s %s: %v %s", key, value, got.problem, got.detail)
		}
		for value in more {
			members := make(map[string]string, context.temp_allocator)
			members[key] = value
			_, got := mail_parse(file(members), true, a)
			testing.expectf(t, got.problem == .Mail_Field && got.detail == key, "%s %s: %v %s", key, value, got.problem, got.detail)
		}
	}
	// The accepted element is written as it was.
	quoted := make(map[string]string, context.temp_allocator)
	quoted["to"] = `["\"Doe, John\" <j@x.test>"]`
	named, fine := mail_parse(file(quoted), true, a)
	testing.expect_value(t, fine.problem, Problem.None)
	mime, built := mime_build(&named, "unused", a)
	testing.expect_value(t, built.problem, Problem.None)
	testing.expectf(t, strings.contains(string(mime), "To: \"Doe, John\" <j@x.test>\r\n"), "%s", string(mime))
	// A domain literal leaves as it was written, in both lists.
	literal := make(map[string]string, context.temp_allocator)
	literal["to"] = `["\"Doe, Jane\" <j@[IPv6:2001:db8::1]>"]`
	literal["cc"] = `["k@[192.0.2.1]"]`
	lit, taken := mail_parse(file(literal), true, a)
	testing.expect_value(t, taken.problem, Problem.None)
	wire, made := mime_build(&lit, "unused", a)
	testing.expect_value(t, made.problem, Problem.None)
	testing.expectf(t, strings.contains(string(wire), "To: \"Doe, Jane\" <j@[IPv6:2001:db8::1]>\r\nCc: k@[192.0.2.1]\r\n"), "%s", string(wire))
	// The limit holds across to and cc, and a pair in one element does not pass it.
	list :: proc(count: int, last := "") -> string {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for i in 0 ..< count {
			if i > 0 {strings.write_byte(&b, ',')}
			strings.write_string(&b, `"r@x.test"`)
		}
		if last != "" {
			if count > 0 {strings.write_byte(&b, ',')}
			strings.write_byte(&b, '"')
			strings.write_string(&b, last)
			strings.write_byte(&b, '"')
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b)
	}
	Limit :: struct {
		to, cc, field: string, // field "" when the mail is taken
	}
	limits := [?]Limit {
		{list(250), list(250), ""},
		{list(251), list(250), "cc"},
		{list(500), list(1), "cc"},
		{list(501), list(1), "to"},
		{list(499), list(0, "a@x.test, b@x.test"), "cc"},
		{list(499, "a@x.test, b@x.test"), list(1), "to"},
	}
	for row, i in limits {
		members := make(map[string]string, context.temp_allocator)
		members["to"], members["cc"] = row.to, row.cc
		parsed, got := mail_parse(file(members), true, a)
		if row.field == "" {
			testing.expectf(t, got.problem == .None && len(parsed.to) + len(parsed.cc) == MAX_RECIPIENTS, "limit %d: %v %s", i, got.problem, got.detail)
		} else {
			testing.expectf(t, got.problem == .Mail_Field && got.detail == row.field, "limit %d: %v %s", i, got.problem, got.detail)
		}
	}
	// A reply or forward needs no subject.
	no_subject := make(map[string]string, context.temp_allocator)
	no_subject["subject"] = ""
	_, without := mail_parse(file(no_subject), false, a)
	testing.expect_value(t, without.problem, Problem.None)
	for text in ([]string{`{"from":"a","from":"b"}`, `[]`, `not json`, ``}) {
		_, got := mail_parse(transmute([]u8)text, true, a)
		testing.expectf(t, got.problem == .Mail_Json, "%s: %v", text, got.problem)
	}
}

@(test)
controls_never_reach_a_header :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	Case :: struct {
		key, before, after: string,
		problem:            Problem,
	}
	cases := [?]Case {
		{"from", `"`, `"`, .Mail_Field},
		{"to", `["`, `"]`, .Mail_Field},
		{"cc", `["`, `"]`, .Mail_Field},
		{"subject", `"`, `"`, .Mail_Field},
		{"inReplyTo", `"`, `"`, .Mail_Field},
		{"references", `["`, `"]`, .Mail_Field},
		{"attachments", `[{"filename":"`, `","contentType":"text/plain","data":""}]`, .Attachment_Name},
		{"attachments", `[{"filename":"a","contentType":"`, `","data":""}]`, .Attachment_Type},
	}
	// The escapes are JSON, so the parsed value holds the control characters.
	for bad in ([]string{`hello\r\nBcc: attacker`, "a\\u0085b"}) {
		for c in cases {
			members := make(map[string]string, context.temp_allocator)
			members[c.key] = strings.concatenate({c.before, bad, c.after}, context.temp_allocator)
			_, got := mail_parse(file(members), true, a)
			testing.expectf(t, got.problem == c.problem, "%s with %s: %v", c.key, bad, got.problem)
		}
	}
}

@(test)
both_base64_alphabets :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	for text in ([]string{"-_8", "+/8=", "-_8=", "+/8"}) {
		data, ok := decode_base64(text, false, a)
		testing.expectf(t, ok && slice.equal(data, []u8{0xfb, 0xff}), "%s: %v %v", text, ok, data)
	}
	for text in ([]string{"A", "A===", "AA=A", "AAA==", "A B", "!!!!"}) {
		_, ok := decode_base64(text, false, a)
		testing.expectf(t, !ok, "%s was accepted", text)
	}
	lines, ok := decode_base64("VGV4\r\ndA==\r\n", true, a)
	testing.expect(t, ok)
	testing.expect_value(t, string(lines), "Text")
	empty, fine := decode_base64("", false, a)
	testing.expect(t, fine && len(empty) == 0)
}

@(test)
names_in_other_scripts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	for written in ([]string{`"山田太郎 <y@example.jp>"`, `"\"山田太郎\" <y@example.jp>"`}) {
		members := make(map[string]string, context.temp_allocator)
		members["from"] = written
		m, got := mail_parse(file(members), true, a)
		testing.expect_value(t, got.problem, Problem.None)
		mime, built := mime_build(&m, "unused", a)
		testing.expect_value(t, built.problem, Problem.None)
		testing.expectf(t, strings.has_prefix(string(mime), "From: =?UTF-8?B?5bGx55Sw5aSq6YOO?= <y@example.jp>\r\n"), "%s", string(mime))
	}
	for value in ([]string{`"山田"`, `"山田 <y@@example.jp>"`, `"<y@example.jp> 山田"`, `"\"\" <山@example.jp>"`}) {
		members := make(map[string]string, context.temp_allocator)
		members["from"] = value
		_, got := mail_parse(file(members), true, a)
		testing.expectf(t, got.problem == .Mail_Field && got.detail == "from", "%s: %v", value, got.problem)
	}
}
