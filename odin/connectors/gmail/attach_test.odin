#+test
package gmail

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
with_parts :: proc(parts: string) -> string {
	return strings.concatenate({`{"id":"m1","threadId":"t1","snippet":"s","payload":{"partId":"","parts":[`, parts, `]}}`}, context.temp_allocator)
}

@(private = "file")
one_part :: proc(part_id, rest: string) -> string {
	return strings.concatenate({`{"partId":"`, part_id, `",`, rest, `}`}, context.temp_allocator)
}

@(private = "file")
signature :: proc(parts: [dynamic]Part) -> string {
	b := fresh()
	for p in parts {
		fmt.sbprintf(&b, "%s|%s|%s|%s|%d|%v;", p.part, p.key, p.filename, p.mime, p.size, p.has_id)
	}
	return strings.to_string(b)
}

// A chain of nested parts. Only the leaf is an attachment. levels counts the
// nested parts arrays under the payload.
@(private = "file")
nested_body :: proc(levels: int) -> string {
	b := fresh()
	strings.write_string(&b, `{"id":"m1","threadId":"t1","snippet":"s","payload":{"partId":""`)
	for level in 1 ..= levels {
		strings.write_string(&b, `,"parts":[{"partId":"`)
		for depth in 1 ..= level {
			if depth > 1 {strings.write_byte(&b, '.')}
			strings.write_byte(&b, '1')
		}
		strings.write_byte(&b, '"')
		if level == levels {strings.write_string(&b, `,"filename":"leaf.txt","body":{"attachmentId":"leaf","size":1}`)}
	}
	for _ in 0 ..< levels {strings.write_string(&b, "}]")}
	strings.write_string(&b, "}}")
	return strings.to_string(b)
}

// n sibling parts that carry no file. They only count as visited parts.
@(private = "file")
sibling_body :: proc(n: int) -> string {
	b := fresh()
	strings.write_string(&b, `{"id":"m1","threadId":"t1","snippet":"s","payload":{"partId":"","parts":[`)
	for i in 1 ..= n {
		if i > 1 {strings.write_byte(&b, ',')}
		strings.write_string(&b, `{"partId":"`)
		strings.write_int(&b, i)
		strings.write_string(&b, `"}`)
	}
	strings.write_string(&b, "]}}")
	return strings.to_string(b)
}

// Both orders of the same parts, with a nested multipart, a repeated attachment
// id, a bare body part and a part that names no attachment id.
@(private = "file")
DETAIL_ARRIVAL :: `{"id":"m1","threadId":"t1","snippet":"hello","sizeEstimate":99,"payload":{"partId":"","mimeType":"multipart/mixed","filename":"","headers":[{"name":"Subject","value":"x"}],"body":{"size":0},"parts":[{"partId":"0","mimeType":"text/plain","filename":"","body":{"size":5,"data":"aGVsbG8"}},{"partId":"10","mimeType":"Text/Plain","filename":"ten.txt","body":{"attachmentId":"att-b","size":12}},{"partId":"2","mimeType":"multipart/mixed","filename":"","body":{"size":0},"parts":[{"partId":"2.1","mimeType":"text/plain","filename":"inner.txt","body":{"attachmentId":"att-a","size":20}},{"partId":"2.2","mimeType":"image/png","filename":"../../etc/passwd","body":{"attachmentId":"att-png","size":7}}]},{"partId":"1","mimeType":"text/plain","filename":"one.txt","body":{"attachmentId":"att-a","size":20}},{"partId":"3","mimeType":"application/octet-stream","filename":"inline.bin","body":{"size":9}}]}}`

@(private = "file")
DETAIL_REVERSED :: `{"id":"m1","threadId":"t1","snippet":"hello","payload":{"partId":"","parts":[{"partId":"3","mimeType":"application/octet-stream","filename":"inline.bin","body":{"size":9}},{"partId":"1","mimeType":"text/plain","filename":"one.txt","body":{"attachmentId":"att-a","size":20}},{"partId":"2","mimeType":"multipart/mixed","filename":"","body":{"size":0},"parts":[{"partId":"2.2","mimeType":"image/png","filename":"../../etc/passwd","body":{"attachmentId":"att-png","size":7}},{"partId":"2.1","mimeType":"text/plain","filename":"inner.txt","body":{"attachmentId":"att-a","size":20}}]},{"partId":"10","mimeType":"Text/Plain","filename":"ten.txt","body":{"attachmentId":"att-b","size":12}},{"partId":"0","mimeType":"text/plain","filename":"","body":{"size":5}}]}}`

@(private = "file")
DETAIL_SIGNATURE :: "1|att-a|one.txt|text/plain|20|true;10|att-b|ten.txt|text/plain|12|true;2.2|att-png|../../etc/passwd|image/png|7|true;3|p.3|inline.bin|application/octet-stream|9|false;"

@(test)
detail_target_masks_nested_parts_and_never_selects_inline_data :: proc(t: ^testing.T) {
	target, st := detail_target("m1", context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	unit := "partId%2Cfilename%2CmimeType%2Cbody%28attachmentId%2Csize%29"
	b := fresh()
	strings.write_string(&b, "/gmail/v1/users/me/messages/m1?format=full&fields=id%2CthreadId%2Csnippet%2Cpayload%28")
	strings.write_string(&b, unit)
	for _ in 0 ..< MAX_PART_DEPTH {
		strings.write_string(&b, "%2Cparts%28")
		strings.write_string(&b, unit)
	}
	// Below the last level only the presence of children is asked for.
	strings.write_string(&b, "%2Cparts%28partId%29")
	for _ in 0 ..< MAX_PART_DEPTH + 1 {strings.write_string(&b, "%29")}
	testing.expect_value(t, target, strings.to_string(b))
	// The mask is balanced and names exactly the nesting limit.
	testing.expect_value(t, strings.count(target, "%28"), strings.count(target, "%29"))
	testing.expect_value(t, strings.count(target, "parts%28"), MAX_PART_DEPTH + 1)
	for word in ([]string{"data", "headers", "from", "bcc", "subject", "raw"}) {
		testing.expectf(t, !strings.contains(strings.to_lower(target, context.temp_allocator), word), "the mask names %s", word)
	}
	for bad in ([]string{"", "../x", "a?b", "a/b", "a b"}) {
		empty, bad_st := detail_target(bad, context.temp_allocator)
		testing.expectf(t, bad_st == .Bad_Response && empty == "", "detail id %q: %v", bad, bad_st)
	}
	// Without memory there is no target at all, never a shorter one.
	f := Flaky{backing = context.temp_allocator, fail_at = 1}
	cut, cut_st := detail_target("m1", flaky_allocator(&f))
	testing.expect_value(t, cut_st, Status.Storage)
	testing.expect_value(t, cut, "")
	testing.expect_value(t, f.calls, 1)
}

@(test)
detail_projection_keeps_unique_nested_parts_in_part_id_order :: proc(t: ^testing.T) {
	m, parts, st := project_detail(as_bytes(DETAIL_ARRIVAL), "m1", context.allocator)
	testing.expect_value(t, st, Status.Ok)
	defer {
		message_destroy(&m, context.allocator)
		parts_destroy(&parts, context.allocator)
	}
	testing.expect_value(t, m.id, "m1")
	testing.expect_value(t, m.thread, "t1")
	testing.expect_value(t, m.snippet, "hello")
	// The repeat of att-a under part 2.1 is dropped and the lowest part id is
	// kept. The bare text part, the multipart containers and the unselected
	// fields never become attachments. The name stays data.
	testing.expect_value(t, signature(parts), DETAIL_SIGNATURE)
	// Arrival order cannot change the kept part.
	other, other_parts, other_st := project_detail(as_bytes(DETAIL_REVERSED), "m1", context.allocator)
	testing.expect_value(t, other_st, Status.Ok)
	defer {
		message_destroy(&other, context.allocator)
		parts_destroy(&other_parts, context.allocator)
	}
	testing.expect_value(t, signature(other_parts), DETAIL_SIGNATURE)
	// No payload means no parts and still a valid message.
	bare, bare_parts, bare_st := project_detail(as_bytes(`{"id":"m1","threadId":"t1","snippet":"s"}`), "m1", context.allocator)
	testing.expect_value(t, bare_st, Status.Ok)
	testing.expect_value(t, len(bare_parts), 0)
	defer {
		message_destroy(&bare, context.allocator)
		parts_destroy(&bare_parts, context.allocator)
	}
	// A part id of exactly the cap and a filename of exactly the cap are fine.
	edge := with_parts(one_part(strings.repeat("1", MAX_PART_ID, context.temp_allocator), strings.concatenate({`"filename":"`, strings.repeat("f", MAX_FILENAME, context.temp_allocator), `","mimeType":"`, strings.repeat("m", MAX_MIME, context.temp_allocator), `"`}, context.temp_allocator)))
	em, edge_parts, edge_st := project_detail(as_bytes(edge), "m1", context.allocator)
	testing.expect_value(t, edge_st, Status.Ok)
	testing.expect_value(t, len(edge_parts), 1)
	defer {
		message_destroy(&em, context.allocator)
		parts_destroy(&edge_parts, context.allocator)
	}
}

@(test)
detail_projection_refuses_hostile_parts_and_bad_identities :: proc(t: ^testing.T) {
	cases := [?]struct {
		label: string,
		body:  string,
		want:  Status,
	} {
		{"another message", `{"id":"m2","threadId":"t1","snippet":"s"}`, .Bad_Response},
		{"snippet is not text", `{"id":"m1","threadId":"t1","snippet":7}`, .Bad_Response},
		{"empty thread", `{"id":"m1","threadId":"","snippet":"s"}`, .Bad_Response},
		{"payload is not an object", `{"id":"m1","threadId":"t1","snippet":"s","payload":7}`, .Bad_Response},
		{"one part id twice", with_parts(strings.concatenate({one_part("1", `"filename":"a"`), ",", one_part("1", `"filename":"b"`)}, context.temp_allocator)), .Bad_Response},
		{
			"one attachment id with two sizes",
			with_parts(strings.concatenate({one_part("1", `"filename":"a","body":{"attachmentId":"x","size":1}`), ",", one_part("2", `"filename":"b","body":{"attachmentId":"x","size":2}`)}, context.temp_allocator)),
			.Bad_Response,
		},
		{"attachment id with a slash", with_parts(one_part("1", `"filename":"a","body":{"attachmentId":"a/b","size":1}`)), .Bad_Response},
		{"empty attachment id", with_parts(one_part("1", `"filename":"a","body":{"attachmentId":"","size":1}`)), .Bad_Response},
		{"numeric attachment id", with_parts(one_part("1", `"filename":"a","body":{"attachmentId":7,"size":1}`)), .Bad_Response},
		{"negative size", with_parts(one_part("1", `"filename":"a","body":{"size":-1}`)), .Bad_Response},
		{"text size", with_parts(one_part("1", `"filename":"a","body":{"size":"1"}`)), .Bad_Response},
		{"fractional size", with_parts(one_part("1", `"filename":"a","body":{"size":1.5}`)), .Bad_Response},
		{"size above the count ceiling", with_parts(one_part("1", `"filename":"a","body":{"size":2147483648}`)), .Bad_Response},
		{"body is not an object", with_parts(one_part("1", `"filename":"a","body":7`)), .Bad_Response},
		{"filename is not text", with_parts(one_part("1", `"filename":7`)), .Bad_Response},
		{"filename with invalid encoding", with_parts(one_part("1", "\"filename\":\"\xff\"")), .Bad_Response},
		{"mime is not text", with_parts(one_part("1", `"filename":"a","mimeType":7`)), .Bad_Response},
		{"part without an id", with_parts(`{"filename":"a"}`), .Bad_Response},
		{"parts is not an array", with_parts(one_part("1", `"filename":"a","parts":{}`)), .Bad_Response},
		{"child is not an object", with_parts(one_part("1", `"parts":[7]`)), .Bad_Response},
		{"duplicate key in a part", with_parts(`{"partId":"1","partId":"2","filename":"a"}`), .Bad_Response},
		{"duplicate size", with_parts(one_part("1", `"filename":"a","body":{"size":1,"size":2}`)), .Bad_Response},
		{"escaped key", with_parts(`{"` + JSON_U + `0066ilename":"a","partId":"1"}`), .Bad_Response},
		{"nested one level too deep", nested_body(MAX_PART_DEPTH + 1), .Limit},
		// The root counts as a visited part, so 200 siblings visit 201.
		{"too many parts", sibling_body(MAX_PARTS), .Limit},
	}
	for c in cases {
		m, parts, st := project_detail(as_bytes(c.body), "m1", context.temp_allocator)
		testing.expectf(t, st == c.want, "%s: got %v, want %v", c.label, st, c.want)
		testing.expectf(t, len(parts) == 0 && m.id == "", "%s: a refusal returned data", c.label)
	}
	for id in ([]string{"a", "1..2", ".1", "1.", "", "1a", "-1", "1 2", strings.repeat("1", MAX_PART_ID + 1, context.temp_allocator)}) {
		_, parts, st := project_detail(as_bytes(with_parts(one_part(id, `"filename":"f"`))), "m1", context.temp_allocator)
		testing.expectf(t, st == .Bad_Response && len(parts) == 0, "part id %q gave %v", id, st)
	}
	huge := make([]u8, MAX_DETAIL + 1, context.temp_allocator)
	_, _, limit := project_detail(huge, "m1", context.temp_allocator)
	testing.expect_value(t, limit, Status.Limit)
	// What real mail carries is shortened or dropped instead of refused.
	bare, _, bare_st := project_detail(as_bytes(`{"id":"m1","threadId":"t1"}`), "m1", context.temp_allocator)
	testing.expect(t, bare_st == .Ok && bare.snippet == "")
	kept := [?]struct {
		rest, name, mime: string,
	} {
		{`"filename":"a\u0000b"`, "a", ""},
		{strings.concatenate({`"filename":"`, strings.repeat("f", MAX_FILENAME + 1, context.temp_allocator), `"`}, context.temp_allocator), strings.repeat("f", MAX_FILENAME, context.temp_allocator), ""},
		{`"filename":"a","mimeType":"text/ plain"`, "a", ""},
		{strings.concatenate({`"filename":"a","mimeType":"`, strings.repeat("m", MAX_MIME + 1, context.temp_allocator), `"`}, context.temp_allocator), "a", ""},
	}
	for c in kept {
		_, parts, st := project_detail(as_bytes(with_parts(one_part("1", c.rest))), "m1", context.temp_allocator)
		testing.expectf(t, st == .Ok && len(parts) == 1, "%s: got %v", c.rest, st)
		if len(parts) == 1 {testing.expectf(t, parts[0].filename == c.name && parts[0].mime == c.mime, "%s: got %q %q", c.rest, parts[0].filename, parts[0].mime)}
	}
	// The limits themselves are accepted, and so is the ordinary part that the
	// escaped key case above spells with an escape.
	for body in ([]string{nested_body(MAX_PART_DEPTH), sibling_body(MAX_PARTS - 1), with_parts(`{"filename":"a","partId":"1"}`)}) {
		_, _, st := project_detail(as_bytes(body), "m1", context.temp_allocator)
		testing.expect_value(t, st, Status.Ok)
	}
}

@(test)
conflicting_repeat_after_a_dropped_duplicate_releases_each_part_once :: proc(t: ^testing.T) {
	// Parts 1 and 2 repeat att-a with one size, so part 2 is dropped and part 3
	// moves into its place. Part 4 then repeats att-a with another size and the
	// whole message is refused. Every part must be released exactly once. This
	// test runs on the tracking allocator so a double release is a bad free.
	body := with_parts(
		strings.concatenate(
			{
				one_part("1", `"filename":"a","body":{"attachmentId":"att-a","size":5}`),
				",",
				one_part("2", `"filename":"b","body":{"attachmentId":"att-a","size":5}`),
				",",
				one_part("3", `"filename":"c","body":{"attachmentId":"att-b","size":1}`),
				",",
				one_part("4", `"filename":"d","body":{"attachmentId":"att-a","size":6}`),
			},
			context.temp_allocator,
		),
	)
	m, parts, st := project_detail(as_bytes(body), "m1", context.allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	testing.expect_value(t, len(parts), 0)
	testing.expect_value(t, m.id, "")
	// The same shape without the conflict keeps parts 1 and 3.
	ok_body := with_parts(
		strings.concatenate(
			{
				one_part("1", `"filename":"a","body":{"attachmentId":"att-a","size":5}`),
				",",
				one_part("2", `"filename":"b","body":{"attachmentId":"att-a","size":5}`),
				",",
				one_part("3", `"filename":"c","body":{"attachmentId":"att-b","size":1}`),
			},
			context.temp_allocator,
		),
	)
	kept, kept_parts, kept_st := project_detail(as_bytes(ok_body), "m1", context.allocator)
	testing.expect_value(t, kept_st, Status.Ok)
	testing.expect_value(t, signature(kept_parts), "1|att-a|a||5|true;3|att-b|c||1|true;")
	message_destroy(&kept, context.allocator)
	parts_destroy(&kept_parts, context.allocator)
}

@(test)
detail_projection_survives_allocation_failure :: proc(t: ^testing.T) {
	// Fail the n-th copy and every later one, for each n. A run either reports
	// a typed failure and returns nothing, or it returns exactly the clean
	// answer. It may never report success with a missing or empty field. The
	// tracking allocator of the test runner reports any leak.
	failures := 0
	for n in 1 ..= 400 {
		f := Flaky {
			backing = context.allocator,
			fail_at = n,
		}
		alloc := flaky_allocator(&f)
		m, parts, st := project_detail(as_bytes(DETAIL_ARRIVAL), "m1", alloc)
		if st == .Ok {
			testing.expectf(t, m.id == "m1" && m.thread == "t1" && m.snippet == "hello", "fail_at %d returned success with %q %q %q", n, m.id, m.thread, m.snippet)
			testing.expectf(t, signature(parts) == DETAIL_SIGNATURE, "fail_at %d returned success with %s", n, signature(parts))
			message_destroy(&m, alloc)
			parts_destroy(&parts, alloc)
		} else {
			failures += 1
			testing.expectf(t, len(parts) == 0 && m.id == "", "fail_at %d returned data with %v", n, st)
		}
		// A run that never reached the failing call is the clean run.
		if f.calls < n {
			testing.expectf(t, st == .Ok, "fail_at %d never failed yet reported %v", n, st)
			break
		}
	}
	testing.expect(t, failures > 0)
}

@(test)
part_plan_decides_before_any_download_at_the_exact_cap :: proc(t: ^testing.T) {
	cases := [?]struct {
		label:    string,
		mime:     string,
		size:     int,
		has_id:   bool,
		status:   Part_Status,
		download: bool,
	} {
		{"text at the cap", "text/plain", MAX_ATTACHMENT, true, .Extracted, true},
		{"text one byte over", "text/plain", MAX_ATTACHMENT + 1, true, .Skipped_Too_Large, false},
		{"empty text", "text/html", 0, true, .Extracted, true},
		{"pdf", "application/pdf", 10, true, .Skipped_Missing_Gemini_Key, false},
		{"pdf at the cap", "application/pdf", MAX_ATTACHMENT, true, .Skipped_Missing_Gemini_Key, false},
		{"pdf over the cap", "application/pdf", MAX_ATTACHMENT + 1, true, .Skipped_Too_Large, false},
		{"binary", "image/png", 7, true, .Metadata_Only, false},
		{"binary over the cap", "image/png", MAX_ATTACHMENT + 1, true, .Skipped_Too_Large, false},
		{"no mime type", "", 3, true, .Metadata_Only, false},
		{"text lookalike", "textual/x", 3, true, .Metadata_Only, false},
		{"no attachment id", "text/plain", 3, false, .Skipped_No_Download, false},
		{"no attachment id over the cap", "text/plain", MAX_ATTACHMENT + 1, false, .Skipped_No_Download, false},
	}
	for c in cases {
		status, download := plan_part(Part{part = "1", key = "k", mime = c.mime, size = c.size, has_id = c.has_id})
		testing.expectf(t, status == c.status && download == c.download, "%s: got %v %v, want %v %v", c.label, status, download, c.status, c.download)
	}
	for s in Part_Status {
		back, ok := part_status_parse(part_status_name(s))
		testing.expectf(t, ok && back == s, "status %v does not round trip", s)
	}
	_, known := part_status_parse("extracted ")
	testing.expect(t, !known)
	_, unknown := part_status_parse("bogus")
	testing.expect(t, !unknown)
	skipped := attachment_of("m1", Part{part = "2.2", key = "att-png", filename = "x.png", mime = "image/png", size = 7, has_id = true}, .Metadata_Only)
	testing.expect_value(t, skipped, Attachment{message = "m1", key = "att-png", part = "2.2", filename = "x.png", mime = "image/png", size = 7, status = .Metadata_Only})
}

@(test)
envelope_decoding_requires_the_stated_size_and_a_clean_encoding :: proc(t: ^testing.T) {
	ok_cases := [?]struct {
		label: string,
		body:  string,
		size:  int,
		text:  string,
	} {
		{"unpadded", `{"size":3,"data":"YWJj"}`, 3, "abc"},
		{"padded", `{"size":2,"data":"YWI="}`, 2, "ab"},
		{"spaced envelope", ` { "size" : 3 , "data" : "YWJj" } `, 3, "abc"},
		{"empty with no data", `{"size":0}`, 0, ""},
		{"empty with data", `{"size":0,"data":""}`, 0, ""},
		{"data before size", `{"data":"YWJj","size":3}`, 3, "abc"},
		{"url alphabet", `{"size":2,"data":"-_8"}`, 2, "\xfb\xff"},
		// Padding counts the same however it is spelled, in either order.
		{"literal padding", `{"size":1,"data":"YQ=="}`, 1, "a"},
		{"literal then escaped", `{"size":1,"data":"YQ=` + JSON_U + `003d"}`, 1, "a"},
		{"escaped then literal", `{"size":1,"data":"YQ` + JSON_U + `003D="}`, 1, "a"},
		{"two escapes", `{"size":1,"data":"YQ` + JSON_U + `003d` + JSON_U + `003D"}`, 1, "a"},
		{"one escape", `{"size":2,"data":"YWI` + JSON_U + `003d"}`, 2, "ab"},
		{"unpadded remainder two", `{"size":1,"data":"YQ"}`, 1, "a"},
		{"unpadded remainder three", `{"size":2,"data":"YWI"}`, 2, "ab"},
	}
	for c in ok_cases {
		prefix, st := decode_envelope(as_bytes(c.body), c.size, context.temp_allocator)
		testing.expectf(t, st == .Ok && string(prefix) == c.text, "%s: got %v %q", c.label, st, string(prefix))
	}
	bad_cases := [?]struct {
		label: string,
		body:  string,
		size:  int,
		want:  Status,
	} {
		{"detail size differs from the envelope", `{"size":3,"data":"YWJj"}`, 4, .Bad_Response},
		{"envelope size differs from the data", `{"size":4,"data":"YWJj"}`, 4, .Bad_Response},
		{"data shorter than the size", `{"size":6,"data":"YWJj"}`, 6, .Bad_Response},
		{"data longer than the size", `{"size":2,"data":"YWJj"}`, 2, .Bad_Response},
		{"standard alphabet", `{"size":3,"data":"YW+j"}`, 3, .Bad_Response},
		{"single trailing sextet", `{"size":3,"data":"YWJjZ"}`, 3, .Bad_Response},
		{"bad padding", `{"size":2,"data":"YWI=="}`, 2, .Bad_Response},
		{"escaped padding after a whole group", `{"size":3,"data":"YWJj` + JSON_U + `003d"}`, 3, .Bad_Response},
		{"interior escaped padding", `{"size":3,"data":"YQ` + JSON_U + `003dAA"}`, 3, .Bad_Response},
		{"interior literal padding", `{"size":3,"data":"YQ=AA"}`, 3, .Bad_Response},
		{"surplus mixed padding", `{"size":1,"data":"YQ==` + JSON_U + `003d"}`, 1, .Bad_Response},
		{"too little padding", `{"size":1,"data":"YQ` + JSON_U + `003d"}`, 1, .Bad_Response},
		{"padding of an impossible length", `{"size":3,"data":"YWJjZ` + JSON_U + `003d` + JSON_U + `003d"}`, 3, .Bad_Response},
		{"unknown key", `{"size":3,"data":"YWJj","extra":1}`, 3, .Bad_Response},
		{"repeated size", `{"size":3,"size":3,"data":"YWJj"}`, 3, .Bad_Response},
		{"repeated data", `{"size":3,"data":"YWJj","data":"YWJj"}`, 3, .Bad_Response},
		{"escaped data", `{"size":3,"data":"YW` + JSON_U + `004aj"}`, 3, .Bad_Response},
		{"leading zero size", `{"size":03,"data":"YWJj"}`, 3, .Bad_Response},
		{"negative size", `{"size":-3,"data":"YWJj"}`, 3, .Bad_Response},
		{"eleven digit size", `{"size":12345678901,"data":""}`, 3, .Bad_Response},
		{"size is text", `{"size":"3","data":"YWJj"}`, 3, .Bad_Response},
		{"trailing bytes", `{"size":3,"data":"YWJj"} x`, 3, .Bad_Response},
		{"not an object", `[3]`, 3, .Bad_Response},
		{"empty body", ``, 0, .Bad_Response},
		{"unterminated", `{"size":3,"data":"YWJj"`, 3, .Bad_Response},
		{"stated size above the cap", `{"size":3,"data":"YWJj"}`, MAX_ATTACHMENT + 1, .Limit},
		{"envelope size above the cap", `{"size":15000001,"data":""}`, 15000001, .Limit},
	}
	for c in bad_cases {
		prefix, st := decode_envelope(as_bytes(c.body), c.size, context.temp_allocator)
		testing.expectf(t, st == c.want && prefix == nil, "%s: got %v, want %v", c.label, st, c.want)
	}
}

// An envelope of size bytes whose data is chars base64 letters 'A', which
// decode to zero bytes. The caller deletes it.
@(private = "file")
zero_envelope :: proc(size, chars: int) -> []u8 {
	hb := fresh()
	strings.write_string(&hb, `{"size":`)
	strings.write_int(&hb, size)
	strings.write_string(&hb, `,"data":"`)
	header := strings.to_string(hb)
	buf := make([]u8, len(header) + chars + 2)
	copy(buf, header)
	for i in 0 ..< chars {buf[len(header) + i] = 'A'}
	buf[len(buf) - 2] = '"'
	buf[len(buf) - 1] = '}'
	return buf
}

@(test)
exact_attachment_limits_hold_in_both_decoders :: proc(t: ^testing.T) {
	// The inspection cap itself is accepted and only the bounded prefix is kept.
	exact := zero_envelope(MAX_ATTACHMENT, MAX_ATTACHMENT / 3 * 4)
	defer delete(exact)
	testing.expectf(t, len(exact) <= envelope_cap(MAX_ATTACHMENT), "an exact envelope of %d bytes needs a cap of %d", len(exact), envelope_cap(MAX_ATTACHMENT))
	testing.expect(t, envelope_cap(MAX_ATTACHMENT) <= MAX_ENVELOPE)
	prefix, st := decode_envelope(exact, MAX_ATTACHMENT, context.allocator)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, len(prefix), MAX_TEXT_PREFIX)
	delete(prefix)
	// The attachment route accepts the same envelope and exports only the size.
	out := fresh()
	testing.expect_value(t, project_attachment(exact, "m1", "a1", &out), Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"messageId":"m1","id":"a1","size":15000000}`)
	// One byte more is a limit failure and decodes nothing.
	over := zero_envelope(MAX_ATTACHMENT + 1, 0)
	defer delete(over)
	over_prefix, over_st := decode_envelope(over, MAX_ATTACHMENT + 1, context.allocator)
	testing.expect_value(t, over_st, Status.Limit)
	testing.expect(t, over_prefix == nil)
	// A longer stream than the stated size is refused even when the stated size
	// fits.
	long := zero_envelope(MAX_ATTACHMENT, MAX_ATTACHMENT / 3 * 4 + 4)
	defer delete(long)
	long_prefix, long_st := decode_envelope(long, MAX_ATTACHMENT, context.allocator)
	testing.expect_value(t, long_st, Status.Bad_Response)
	testing.expect(t, long_prefix == nil)
	// Anything above the envelope cap is refused before it is scanned.
	huge := make([]u8, MAX_ENVELOPE + 1)
	defer delete(huge)
	_, huge_st := decode_envelope(huge, 0, context.allocator)
	testing.expect_value(t, huge_st, Status.Limit)
	// The prefix is bounded for sizes between the prefix and the cap.
	mid := zero_envelope(300000, 400000)
	defer delete(mid)
	mid_prefix, mid_st := decode_envelope(mid, 300000, context.allocator)
	testing.expect_value(t, mid_st, Status.Ok)
	testing.expect_value(t, len(mid_prefix), MAX_TEXT_PREFIX)
	delete(mid_prefix)
	// The request cap follows the stated size and never passes the envelope cap.
	testing.expect_value(t, envelope_cap(0), ENVELOPE_SLACK)
	testing.expect_value(t, envelope_cap(3), 4 + ENVELOPE_SLACK)
	testing.expect_value(t, envelope_cap(MAX_COUNT), MAX_ENVELOPE)
}

@(test)
extract_reads_only_the_bounded_prefix_for_preview_and_category :: proc(t: ^testing.T) {
	part := Part{part = "1", key = "att-a", filename = "n.txt", mime = "text/plain", size = 28, has_id = true}
	small := attachment_extract("m1", part, as_bytes("Quarterly  INVOICE total\n\n7 "), context.temp_allocator)
	testing.expect_value(t, small.status, Part_Status.Extracted)
	testing.expect_value(t, small.category, "billing")
	testing.expect_value(t, small.summary, "Quarterly INVOICE total 7")
	testing.expect_value(t, small.message, "m1")
	testing.expect_value(t, small.key, "att-a")
	testing.expect_value(t, small.part, "1")
	testing.expect_value(t, small.filename, "n.txt")
	testing.expect_value(t, small.mime, "text/plain")
	testing.expect_value(t, small.size, 28)
	// A word past byte 256000 is never seen. 'report' leads the text.
	beyond := make([]u8, MAX_TEXT_PREFIX + 8, context.temp_allocator)
	for i in 0 ..< len(beyond) {beyond[i] = 'a'}
	copy(beyond[:], "report ")
	copy(beyond[MAX_TEXT_PREFIX:], " invoice")
	cut := attachment_extract("m1", part, beyond, context.temp_allocator)
	testing.expect_value(t, cut.category, "report")
	testing.expect_value(t, len(cut.summary), MAX_SUMMARY_SCALARS)
	// The same word inside the first 256000 bytes is seen.
	inside := make([]u8, MAX_TEXT_PREFIX + 1, context.temp_allocator)
	for i in 0 ..< len(inside) {inside[i] = 'a'}
	copy(inside[MAX_TEXT_PREFIX - 10:], "invoice")
	seen := attachment_extract("m1", part, inside, context.temp_allocator)
	testing.expect_value(t, seen.category, "billing")
	// A code point split by the cap is dropped rather than replaced.
	split := make([]u8, MAX_TEXT_PREFIX + 1, context.temp_allocator)
	for i in 0 ..< len(split) {split[i] = 'a'}
	split[MAX_TEXT_PREFIX - 1] = 0xE3
	split[MAX_TEXT_PREFIX] = 0x81
	whole := text_normalize(split, MAX_TEXT_PREFIX, context.temp_allocator)
	testing.expect_value(t, len(whole), MAX_TEXT_PREFIX - 1)
	testing.expect(t, !strings.contains(whole, "�"))
	testing.expect_value(t, attachment_extract("m1", part, split, context.temp_allocator).category, "text_attachment")
	// A file with no letters has a category and an empty preview.
	blank := attachment_extract("m1", part, as_bytes(" \n\t "), context.temp_allocator)
	testing.expect_value(t, blank.summary, "")
	testing.expect_value(t, blank.category, "text_attachment")
}
