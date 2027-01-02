#+test
// Messages are written by hand. The decoder returns the bytes it was given.
package connector_apple

import "core:strings"
import "core:testing"

@(private = "file")
body_of :: proc(t: ^testing.T, source: string, loc := #caller_location) -> string {
	seen_count = 0
	text, st := mail_body(source, fake_decode, context.temp_allocator)
	testing.expect_value(t, st, Status.Ok, loc = loc)
	return text
}

@(test)
mime_selection :: proc(t: ^testing.T) {
	alternative := "Content-Type: multipart/alternative; boundary=a\n\n--a\nContent-Type: text/html\n\n<i>x</i>\n--a\nContent-Type: text/plain\n\nPlain body\n--a--\n"
	testing.expect_value(t, body_of(t, alternative), "Plain body")
	testing.expect_value(t, seen_count, 1)
	testing.expect_value(t, body_of(t, "Content-Type: text/html\n\n<b>HTML</b>"), "<b>HTML</b>")
	mixed := "Content-Type: multipart/mixed; boundary=m\n\n--m\n\nMessage body\n--m\nContent-Type: image/png\n\nPNG\n--m\nContent-Type: text/plain\nContent-Disposition: ATTACHMENT; filename=a.txt\n\nsecret\n--m--\n"
	testing.expect_value(t, body_of(t, mixed), "Message body")
	nested := "Content-Type: multipart/mixed; boundary=m\n\n--m\nContent-Type: multipart/alternative; boundary=a\n\n--a\nContent-Type: text/html\n\n<p>\n--a\nContent-Type: text/plain\n\none\n--a--\n\n--m\nContent-Type: text/plain\n\ntwo\n--m--\n"
	testing.expect_value(t, body_of(t, nested), "one\ntwo")
	testing.expect_value(t, body_of(t, "Content-Type: image/png\n\nPNG"), "")
}

@(test)
mime_framing :: proc(t: ^testing.T) {
	testing.expect_value(t, body_of(t, "Subject: x\n\nbody\r\n\r\nrest"), "body\r\n\r\nrest")
	ending := "Content-Type: multipart/mixed; boundary=x\r\n\r\n--x\r\n\r\nhello\r\n\r\n--x--\r\n"
	testing.expect_value(t, body_of(t, ending), "hello\r\n")
	testing.expect_value(t, body_of(t, "\r\nbare"), "bare")
	quoted := "Content-Type: multipart/mixed; boundary=\"a;b\"\n\n--a;b \t\n\ninner\n--a;b--\n"
	testing.expect_value(t, body_of(t, quoted), "inner")
	folded := "Content-Type: multipart/mixed;\n boundary=x\n\nbefore\n--x\n\nunfinished"
	testing.expect_value(t, body_of(t, folded), "unfinished")
}

@(test)
mime_encodings :: proc(t: ^testing.T) {
	latin := "Content-Type: text/plain; charset=iso-8859-1\nContent-Transfer-Encoding: quoted-printable\n\ncaf=E9"
	testing.expect_value(t, body_of(t, latin), "caf\xe9")
	testing.expect_value(t, seen_types[0], "text/plain; charset=iso-8859-1")
	soft := "Content-Transfer-Encoding: Quoted-Printable\n\nab=\r\ncd=\nef =ZZ ="
	testing.expect_value(t, body_of(t, soft), "abcdef =ZZ =")
	testing.expect_value(t, body_of(t, "Content-Transfer-Encoding: base64\n\naGVs\r\nbG8="), "hello")
	testing.expect_value(t, body_of(t, "Content-Transfer-Encoding: base64\n\n!!!!"), "!!!!")
	// Mail already decoded this text: its old charset is not applied again.
	testing.expect_value(t, body_of(t, "Content-Type: text/html; charset=shift_jis\n\né"), "é")
	testing.expect_value(t, seen_types[0], "text/html; charset=utf-8")
}

// levels entities deep: levels - 1 multiparts around one leaf.
@(private = "file")
nested :: proc(levels: int) -> string {
	s := "\nx"
	for i in 1 ..< levels {
		b := strings.builder_make(context.temp_allocator)
		name := strings.repeat("b", i, context.temp_allocator)
		for part in ([]string{"Content-Type: multipart/mixed; boundary=", name, "q\n\n--", name, "q\n", s, "\n--", name, "q--\n"}) {
			strings.write_string(&b, part)
		}
		s = strings.to_string(b)
	}
	return s
}

// One root with children leaves: children + 1 parts.
@(private = "file")
wide :: proc(children: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "Content-Type: multipart/mixed; boundary=w\n\n")
	for _ in 0 ..< children {strings.write_string(&b, "--w\n\nx\n")}
	strings.write_string(&b, "--w--\n")
	return strings.to_string(b)
}

@(test)
mime_limits :: proc(t: ^testing.T) {
	testing.expect_value(t, body_of(t, nested(32)), "x")
	_, deep := mail_body(nested(33), fake_decode, context.temp_allocator)
	testing.expect_value(t, deep, Status.Too_Large)
	testing.expect_value(t, len(body_of(t, wide(999))), 999 * 2 - 1)
	_, many := mail_body(wide(1000), fake_decode, context.temp_allocator)
	testing.expect_value(t, many, Status.Too_Large)

	huge := strings.repeat("a", MAX_CONTENT + 1)
	defer delete(huge)
	seen_count = 0
	_, st := mail_body(huge, fake_decode, context.temp_allocator)
	testing.expect_value(t, st, Status.Too_Large)
	testing.expect_value(t, seen_count, 0)
}
