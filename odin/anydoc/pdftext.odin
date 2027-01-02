package anydoc

import "core:unicode/utf8"

// Decode one normalized PDF scalar, including validation used by both passes.
@(private)
pdf_scalar :: proc(units: []u16, i: ^int) -> (c: rune, f: Failure) {
 u := units[i^]; i^ += 1
 switch {
 case u >= 0xD800 && u <= 0xDBFF:
  if i^ >= len(units) || units[i^] < 0xDC00 || units[i^] > 0xDFFF {return 0, .Malformed}
  c = rune(0x10000 + ((u32(u) - 0xD800) << 10) + (u32(units[i^]) - 0xDC00)); i^ += 1
 case u >= 0xDC00 && u <= 0xDFFF:
  return 0, .Malformed
 case u == '\r':
  if i^ < len(units) && units[i^] == '\n' {i^ += 1}
  c = '\n'
 case:
  c = rune(u)
 }
 if (c < 0x20 && c != '\t' && c != '\n') || c == 0x7f || (c >= 0x80 && c <= 0x9f) {return 0, .Malformed}
 return c, .None
}

// Decide whether a short native prefix already proves loss, without writing.
// A final high surrogate is incomplete and is left for a possible full retry.
pdf_prefix_loss :: proc(s: ^Sink, units: []u16, first: bool) -> (loss: bool, f: Failure) {
 view := units
 if len(view) > 0 && view[len(view)-1] >= 0xD800 && view[len(view)-1] <= 0xDBFF {view = view[:len(view)-1]}
 loss = s.omitted
 available := len(s.buf) - s.len
 blocked := s.full
 if !first {
  if blocked || available < 1 {loss = true; blocked = true} else {available -= 1}
 }
 i := 0
 for i < len(view) {
  c, err := pdf_scalar(view, &i)
  if err != .None {return false, err}
  _, width := utf8.encode_rune(c)
  ws := c == ' ' || c == '\t' || c == '\n'
  if blocked || width > available {
   blocked = true
   if !ws {loss = true}
  } else {available -= width}
 }
 return loss, .None
}

// Append one complete or terminal PDF page. `units` remains borrowed.
pdf_append_page :: proc(s: ^Sink, units: []u16, first: bool) -> Failure {
 if !first {sink_put_string(s, "\n")}
 mark := s.len
 i := 0
 for i < len(units) {
  c, f := pdf_scalar(units, &i)
  if f != .None {return f}
  ws := c == ' ' || c == '\t' || c == '\n'
  sink_put_rune(s, c, !ws)
  if !ws && !s.full {mark = s.len}
 }
 if !s.omitted {
  s.len = mark
  if s.len < len(s.buf) {s.full = false}
 }
 return .None
}
