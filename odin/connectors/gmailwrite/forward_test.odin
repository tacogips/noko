#+test
package connector_gmailwrite

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
to := [1]string{"recipient@example.test"}

@(private = "file")
sample :: proc() -> Mail {
	return {from = "sender@example.test", to = to[:], subject = "Hello", text = "Text"}
}

// The original of the Rust tests.
@(private = "file")
ORIGINAL :: "From: author@example.test\r\nDate: Thu, 1 Jan 1970 00:00:00 +0000\r\nSubject: Topic\r\n" +
	"Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\nUXVvdGVkIG9yaWdpbmFs"

@(test)
reply_headers :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	m := sample()
	got := reply_apply(&m, "Topic", " <new@example.test> ", "<old@example.test>", a)
	testing.expect_value(t, got.problem, Problem.None)
	testing.expect_value(t, m.subject, "Re: Topic")
	testing.expect_value(t, m.in_reply_to, "<new@example.test>")
	testing.expect_value(t, strings.join(m.references, " ", a), "<old@example.test> <new@example.test>")

	again := reply_apply(&m, "re: x", "<new@example.test>", "<old@example.test>\r\n <new@example.test> bad\x01id", a)
	testing.expect_value(t, again.problem, Problem.None)
	testing.expect_value(t, m.subject, "re: x")
	testing.expect_value(t, strings.join(m.references, " ", a), "<old@example.test> <new@example.test>")

	cleaned := reply_apply(&m, "a\r\nBcc: x", "<i@x>", "", a)
	testing.expect_value(t, cleaned.problem, Problem.None)
	testing.expect_value(t, m.subject, "Re: a  Bcc: x")
	for id in ([]string{"", "  ", "a b"}) {
		refused := reply_apply(&m, "Topic", id, "", a)
		testing.expectf(t, refused.problem == .Original_Id, "%q: %v", id, refused.problem)
	}
}

@(test)
quoted_forward :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	original := ORIGINAL
	m := sample()
	got := forward_apply(&m, transmute([]u8)original, false, a)
	testing.expect_value(t, got.problem, Problem.None)
	testing.expect_value(t, m.subject, "Fwd: Topic")
	testing.expect_value(
		t,
		m.text,
		"Text\n\n---------- Forwarded message ----------\nFrom: author@example.test\n" +
		"Date: Thu, 1 Jan 1970 00:00:00 +0000\nSubject: Topic\n\n> Quoted original\n",
	)
	testing.expect_value(t, len(m.attachments), 0)

	whole := sample()
	attached := forward_apply(&whole, transmute([]u8)original, true, a)
	testing.expect_value(t, attached.problem, Problem.None)
	testing.expect_value(t, whole.text, "Text")
	testing.expect_value(t, len(whole.attachments), 1)
	if len(whole.attachments) == 1 {
		testing.expect_value(t, whole.attachments[0].name, "forwarded.eml")
		testing.expect_value(t, whole.attachments[0].content_type, "message/rfc822")
		testing.expect_value(t, string(whole.attachments[0].bytes), ORIGINAL)
	}
	nested_prefix :: "From: author@example.test\r\nDate: today\r\nSubject: Topic\r\n" +
		"Content-Type: multipart/mixed; boundary=b\r\n\r\n" +
		"--b\r\nContent-Type: multipart/alternative; boundary=a\r\n" +
		"Content-Disposition: AtTaChMeNt;\r\n filename=x\r\n\r\n" +
		"--a\r\n\r\nPRIVATE-PART\r\n--a--\r\n"
	nested := nested_prefix + "--b\r\n\r\nBODY\r\n--b--\r\n"
	quoted := sample()
	result := forward_apply(&quoted, transmute([]u8)nested, false, a)
	testing.expect_value(t, result.problem, Problem.None)
	testing.expect_value(t, quoted.text, "Text\n\n---------- Forwarded message ----------\n" +
		"From: author@example.test\nDate: today\nSubject: Topic\n\n> BODY\n")
	attachment_only := nested_prefix + "--b--\r\n"
	empty := sample()
	no_text := forward_apply(&empty, transmute([]u8)attachment_only, false, a)
	testing.expect_value(t, no_text.problem, Problem.Original_Text)
	no_body := "Subject: x"
	refused := forward_apply(&whole, transmute([]u8)no_body, false, a)
	testing.expect_value(t, refused.problem, Problem.Original_Raw)
}

@(private = "file")
Refused_Once :: struct {
	at, seen: int,
	hit:      bool,
}

@(private = "file")
refused_once :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refused_Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			r.seen += 1
			if r.seen == r.at {
				r.hit = true
				return nil, .Out_Of_Memory
			}
		}
	}
	backing := context.temp_allocator
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Each allocation of a quoting forward refused alone. The first part that may be
// quoted is encoded and a second one reads otherwise: the second is never taken
// for a first that could not be decoded, and a word never stays undecoded.
@(private = "file")
check_refused_forward :: proc(t: ^testing.T) {
	HEAD :: "From: =?UTF-8?B?5bGx?= =?utf-8?Q?_x?=\r\nDate: today\r\nSubject: Topic\r\n" +
		"Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n"
	TAIL :: "\r\n--b\r\nContent-Type: text/plain\r\n\r\nSecond\r\n--b--\r\n"
	QUOTE :: "Text\n\n---------- Forwarded message ----------\nFrom: 山 x\nDate: today\nSubject: Topic\n\n> First\n"
	BROKEN :: "Text\n\n---------- Forwarded message ----------\nFrom: =?UTF-8?B?A?=\nDate: today\nSubject: Topic\n\n> Second\n"
	rows := [?]struct {
		raw, want: string,
	} {
		{HEAD + "Content-Transfer-Encoding: base64\r\n\r\nRmlyc3Q=" + TAIL, QUOTE},
		{HEAD + "Content-Transfer-Encoding: quoted-printable\r\n\r\nFir=73t" + TAIL, QUOTE},
		// A malformed word stays and a part that is not base64 is passed over.
		{"From: =?UTF-8?B?A?=\r\nDate: today\r\nSubject: Topic\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n" +
		 "--b\r\nContent-Transfer-Encoding: base64\r\n\r\n!!!!" + TAIL, BROKEN},
	}
	for row in rows {
		done := false
		for at in 1 ..< 128 {
			refusal := Refused_Once{at = at}
			a := mem.Allocator{refused_once, &refusal}
			m := sample()
			got := forward_apply(&m, transmute([]u8)row.raw, false, a, a)
			if refusal.hit {
				testing.expectf(t, got.problem == .Memory, "allocation %d: %v", at, got.problem)
				testing.expectf(t, m.text == "Text" && m.subject == "Hello" && m.attachments == nil, "allocation %d changed the mail: %q", at, m.text)
				continue
			}
			testing.expect_value(t, got.problem, Problem.None)
			testing.expect_value(t, m.text, row.want)
			testing.expect_value(t, m.subject, "Fwd: Topic")
			testing.expect(t, at > 6, "too few allocations were refused")
			done = true
			break
		}
		testing.expect(t, done, "the refusals never ended")
	}
}

@(test)
text_part_is_found :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	nested := "Content-Type: multipart/mixed; boundary=\"ab\"\r\n\r\n" +
		"--ab\r\nContent-Type: multipart/alternative; boundary=abc\r\n\r\n" +
		"--abc\r\nContent-Type: text/html\r\n\r\n<p>\r\n" +
		"--abc\r\nContent-Type: text/plain\r\n\r\nfound --ab in the middle\r\n" +
		"--abc--\r\n--ab--\r\n"
	attached := "Content-Type: multipart/mixed; boundary=b\r\n\r\n" +
		"--b\r\nContent-Type: text/plain\r\nContent-Disposition: attachment; filename=a.txt\r\n\r\nfile\r\n" +
		"--b\r\n\r\nbody\r\n--b--\r\n"
	attached_tree :: "Content-Type: multipart/mixed; boundary=b\r\n\r\n" +
		"--b\r\nContent-Type: multipart/alternative; boundary=a\r\n" +
		"Content-Disposition: AtTaChMeNt;\r\n filename=x\r\n\r\n" +
		"--a\r\nContent-Type: text/plain\r\n\r\nPRIVATE-PART\r\n--a--\r\n"
	sibling :: "--b\r\nContent-Type: text/plain\r\n\r\nBODY\r\n--b--\r\n"
	printed := "Content-Type: text/plain; charset=\"US-ASCII\"\r\nContent-Transfer-Encoding: Quoted-Printable\r\n\r\na long=\r\n line=21"
	Case :: struct {
		message, want: string,
		found:         bool,
	}
	cases := [?]Case {
		{nested, "found --ab in the middle", true},
		{attached, "body", true},
		{attached_tree + sibling, "BODY", true},
		{attached_tree + "--b--\r\n", "", false},
		{"Content-Type: multipart/mixed; boundary=b\r\n\r\n" +
		 "--b\r\nContent-Type: multipart/alternative; boundary=a\r\n\r\n" +
		 "--a\r\nContent-Type: text/plain\r\n\r\nPRIVATE-PART\r\n--a--\r\n" + sibling, "PRIVATE-PART", true},
		{printed, "a long line!", true},
		{"Content-Type: text/html\r\n\r\n<p>x</p>", "", false},
		{"Content-Type: text/plain; charset=ISO-2022-JP\r\n\r\nx", "", false},
		{"Content-Transfer-Encoding: uuencode\r\n\r\nx", "", false},
		{"Content-Type: multipart/mixed\r\n\r\nx", "", false},
	}
	for c in cases {
		parts := 0
		memory := false
		text, found := find_text(c.message, 0, &parts, a, &memory)
		testing.expect(t, !memory)
		testing.expectf(t, found == c.found && text == c.want, "%q: %v %q", c.message, found, text)
	}
}

@(test)
forwarded_file :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	Case :: struct {
		original, part: string,
	}
	cases := [?]Case {
		{"Subject: s\r\n\r\nx\r\n", "Content-Transfer-Encoding: 7bit\r\n\r\nSubject: s\r\n\r\nx\r\n\r\n--B--\r\n"},
		{"Subject: s\r\n\r\né", "Content-Transfer-Encoding: 8bit\r\n\r\nSubject: s\r\n\r\né\r\n--B--\r\n"},
		{"Subject: s\n\nx", "Content-Transfer-Encoding: base64\r\n\r\nU3ViamVjdDogcwoKeA==\r\n--B--\r\n"},
	}
	for c in cases {
		m := sample()
		got := forward_apply(&m, transmute([]u8)c.original, true, a)
		testing.expect_value(t, got.problem, Problem.None)
		data, built := mime_build(&m, "B", a)
		testing.expect_value(t, built.problem, Problem.None)
		want := strings.concatenate({"filename=\"forwarded.eml\"\r\n", c.part}, a)
		testing.expectf(t, strings.has_suffix(string(data), want), "%q: %s", c.original, string(data))
	}
}

@(test)
encoded_words_in_quotes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	cases := [?][2]string {
		{"=?UTF-8?B?5bGx55Sw?= =?utf-8?Q?_x?=", "山田 x"},
		{"=?us-ascii?q?a=3Db?= and =?UTF-8?B?5bGx?=", "a=b and 山"},
		{"=?ISO-2022-JP?B?GyRCJDMbKEI=?=", "=?ISO-2022-JP?B?GyRCJDMbKEI=?="},
		{"=?UTF-8?B?A?= =?UTF-8?X?y?=", "=?UTF-8?B?A?= =?UTF-8?X?y?="},
		{"=?UTF-8?Q?broken", "=?UTF-8?Q?broken"},
	}
	for c in cases {
		got, ok := decode_words(c[0], a)
		testing.expectf(t, ok && got == c[1], "%q: %q", c[0], got)
	}
	check_header_decodes(t)
	check_refused_forward(t)
}

// Every word of a mixed run is decoded once, and the number of allocations does
// not grow with the number of words.
@(private = "file")
check_header_decodes :: proc(t: ^testing.T) {
	Row :: struct {
		source, want: string,
		words:        int,
	}
	UNIT :: "=?UTF-8?B?5bGx?= \t=?utf-8?Q?_x?=  =?us-ascii?q?a=3Db?="
	rows := [?]Row {
		{UNIT, "山 xa=b", 3},
		// Malformed and foreign neighbours keep their white space.
		{"=?UTF-8?B?5bGx?= =?UTF-8?B?A?= =?utf-8?Q?y?=\t=?ISO-2022-JP?B?GyRC?=  ", "山 =?UTF-8?B?A?= y\t=?ISO-2022-JP?B?GyRC?=  ", 2},
		{"=?utf-8?Q?y?=  z =?utf-8?Q?=4?= =?utf-8?Q?w?= ", "y  z =?utf-8?Q?=4?= w ", 2},
		{strings.repeat(UNIT + " ", 64, context.temp_allocator), strings.concatenate({strings.repeat("山 xa=b", 64, context.temp_allocator), " "}, context.temp_allocator), 192},
	}
	for row in rows {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		a := mem.tracking_allocator(&track)
		decodes := 0
		got, ok := decode_words(row.source, a, &decodes)
		testing.expectf(t, ok && got == row.want, "%q: %q", row.source, got)
		testing.expect_value(t, decodes, row.words)
		testing.expect_value(t, track.total_allocation_count, 1)
		// got starts the one block.
		mem.free(raw_data(got), a)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}
