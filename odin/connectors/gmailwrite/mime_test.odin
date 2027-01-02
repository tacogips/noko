#+test
package connector_gmailwrite

import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
to := [1]string{"recipient@example.test"}

@(private = "file")
sample :: proc() -> Mail {
	return {from = "sender@example.test", to = to[:], subject = "Hello", text = "Text"}
}

// The 168 bytes before the body of the sample mail.
@(private = "file")
HEADERS :: "From: sender@example.test\r\n" +
	"To: recipient@example.test\r\n" +
	"Subject: Hello\r\n" +
	"MIME-Version: 1.0\r\n" +
	"Content-Type: text/plain; charset=UTF-8\r\n" +
	"Content-Transfer-Encoding: base64\r\n" +
	"\r\n"

@(private = "file")
build :: proc(t: ^testing.T, m: ^Mail) -> string {
	data, trouble := mime_build(m, "BOUNDARY", context.temp_allocator)
	testing.expect_value(t, trouble.problem, Problem.None)
	return string(data)
}

// No line of the header block is longer than RFC 5322 allows.
@(private = "file")
longest_line :: proc(s: string) -> int {
	longest := 0
	rest := s
	for line in next_line(&rest) {longest = max(longest, len(line))}
	return longest
}

@(test)
plain_mail_is_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, len(HEADERS), 168)
	m := sample()
	testing.expect_value(t, build(t, &m), HEADERS + "VGV4dA==\r\n")
	payload, _ := payload_build(transmute([]u8)string("hi?>"), "t1", false, context.temp_allocator)
	testing.expect_value(t, string(payload), `{"raw":"aGk_Pg","threadId":"t1"}`)
	wrapped, _ := payload_build(transmute([]u8)string("hi"), "", true, context.temp_allocator)
	testing.expect_value(t, string(wrapped), `{"message":{"raw":"aGk"}}`)
	bare, _ := metadata_build("", true, context.temp_allocator)
	testing.expect_value(t, string(bare), `{}`)
	threaded, _ := metadata_build("t1", true, context.temp_allocator)
	testing.expect_value(t, string(threaded), `{"message":{"threadId":"t1"}}`)
	sent, _ := metadata_build("t1", false, context.temp_allocator)
	testing.expect_value(t, string(sent), `{"threadId":"t1"}`)
}

@(test)
multipart_is_exact :: proc(t: ^testing.T) {
	content := [3]u8{'a', 'b', 'c'}
	parts := [1]Attachment{{"note.txt", "text/plain", content[:]}}
	m := sample()
	m.attachments = parts[:]
	want := "From: sender@example.test\r\n" +
		"To: recipient@example.test\r\n" +
		"Subject: Hello\r\n" +
		"MIME-Version: 1.0\r\n" +
		"Content-Type: multipart/mixed; boundary=\"BOUNDARY\"\r\n" +
		"\r\n" +
		"--BOUNDARY\r\n" +
		"Content-Type: text/plain; charset=UTF-8\r\n" +
		"Content-Transfer-Encoding: base64\r\n" +
		"\r\n" +
		"VGV4dA==\r\n" +
		"--BOUNDARY\r\n" +
		"Content-Type: text/plain\r\n" +
		"Content-Disposition: attachment; filename=\"note.txt\"\r\n" +
		"Content-Transfer-Encoding: base64\r\n" +
		"\r\n" +
		"YWJj\r\n" +
		"--BOUNDARY--\r\n"
	testing.expect_value(t, build(t, &m), want)
}

@(test)
size_limit_is_exact :: proc(t: ^testing.T) {
	// 19,156,554 bytes are 25,542,072 base64 characters in 336,080 lines,
	// 26,214,232 bytes, which with the 168 header bytes is exactly 25 MiB.
	text, err := make([]u8, 19_156_555)
	testing.expect(t, err == nil)
	defer delete(text)
	for &c in text {c = 'x'}
	m := sample()
	m.text = string(text[:19_156_554])
	data, trouble := mime_build(&m, "BOUNDARY", context.allocator)
	testing.expect_value(t, trouble.problem, Problem.None)
	testing.expect_value(t, len(data), 26_214_400)
	delete(data)
	m.text = string(text)
	over, refused := mime_build(&m, "BOUNDARY", context.allocator)
	testing.expect_value(t, refused.problem, Problem.Too_Large)
	testing.expect(t, over == nil)
}

@(test)
subjects_wrap :: proc(t: ^testing.T) {
	m := sample()
	m.subject = strings.repeat("郵便", 20, context.temp_allocator)
	want := "Subject: =?UTF-8?B?6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO1?=\r\n" +
		" =?UTF-8?B?5L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/?=\r\n" +
		" =?UTF-8?B?6YO15L6/6YO15L6/6YO15L6/6YO15L6/6YO15L6/?=\r\n" +
		"MIME-Version: 1.0\r\n"
	got := build(t, &m)
	testing.expectf(t, strings.contains(got, want), "%s", got)
}

@(test)
long_headers_fold :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	recipients := make([]string, 60, a)
	for &r in recipients {r = "recipient@example.test"}
	ids := make([]string, 100, a)
	for &id in ids {id = "<identifier@example.test>"}
	m := sample()
	m.to, m.references = recipients, ids
	m.subject = strings.repeat("word ", 400, a)
	got := build(t, &m)
	testing.expect(t, longest_line(got) <= 998)
	// Unfolding gives the lists and the subject back.
	unfolded, _ := strings.replace_all(got, ",\r\n ", ", ", a)
	unfolded, _ = strings.replace_all(unfolded, "\r\n ", " ", a)
	to_line := strings.concatenate({"To: ", strings.join(recipients, ", ", a), "\r\n"}, a)
	testing.expect(t, strings.contains(unfolded, to_line))
	id_line := strings.concatenate({"References: ", strings.join(ids, " ", a), "\r\n"}, a)
	testing.expect(t, strings.contains(unfolded, id_line))
	testing.expect(t, strings.contains(unfolded, strings.concatenate({"Subject: ", m.subject, "\r\n"}, a)))
	m.subject = strings.repeat("x", MAX_LINE + 1, a)
	_, refused := mime_build(&m, "BOUNDARY", a)
	testing.expect_value(t, refused.problem, Problem.Mail_Field)
	testing.expect_value(t, refused.detail, "subject")
}

@(test)
file_names :: proc(t: ^testing.T) {
	parts := [2]Attachment{{"請求書.pdf", "application/pdf", nil}, {`a"b.txt`, "text/plain", nil}}
	m := sample()
	m.attachments = parts[:]
	got := build(t, &m)
	first := "filename=\"___.pdf\";\r\n filename*=UTF-8''%E8%AB%8B%E6%B1%82%E6%9B%B8.pdf\r\n"
	testing.expectf(t, strings.contains(got, first), "%s", got)
	testing.expect(t, strings.contains(got, "filename=\"a_b.txt\";\r\n filename*=UTF-8''a%22b.txt\r\n"))
}
