package pdfinspect

// One-line JSON for the five reads. The writer is capped at MAX_JSON bytes
// including the newline. Names are valid UTF-8 and are escaped only where
// JSON requires it.

import "core:mem"

@(private)
Writer :: struct {
	buf:  [dynamic]u8,
	oom:  bool,
	over: bool,
}

@(private)
w_byte :: proc(w: ^Writer, c: u8) {
	if w.oom || w.over {
		return
	}
	if len(w.buf) >= MAX_JSON {
		w.over = true
		return
	}
	if _, err := append(&w.buf, c); err != nil {
		w.oom = true
	}
}

@(private)
w_str :: proc(w: ^Writer, s: string) {
	for k in 0 ..< len(s) {
		w_byte(w, s[k])
	}
}

@(private)
w_u64 :: proc(w: ^Writer, v: u64) {
	tmp: [20]u8
	k := len(tmp)
	x := v
	for {
		k -= 1
		tmp[k] = u8('0') + u8(x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	for c in tmp[k:] {
		w_byte(w, c)
	}
}

@(private)
w_json :: proc(w: ^Writer, s: string) {
	hex := "0123456789abcdef"
	w_byte(w, '"')
	for k in 0 ..< len(s) {
		c := s[k]
		switch {
		case c == '"':
			w_str(w, `\"`)
		case c == '\\':
			w_str(w, `\\`)
		case c < 0x20 || c == 0x7F:
			w_str(w, `\u00`)
			w_byte(w, hex[c >> 4])
			w_byte(w, hex[c & 15])
		case:
			w_byte(w, c)
		}
	}
	w_byte(w, '"')
}

@(private)
w_filters :: proc(w: ^Writer, flate: bool) {
	if flate {
		w_str(w, `["FlateDecode"]`)
	} else {
		w_str(w, "[]")
	}
}

@(private)
w_attachment :: proc(w: ^Writer, r: Attachment) {
	w_str(w, `{"index":`)
	w_u64(w, u64(r.index))
	w_str(w, `,"source":`)
	w_str(w, `"tree"` if r.source == .Tree else `"annotation"`)
	w_str(w, `,"name":`)
	w_json(w, r.name)
	w_str(w, `,"subtype":`)
	if r.has_subtype {
		w_json(w, r.subtype)
	} else {
		w_str(w, "null")
	}
	w_str(w, `,"filters":`)
	w_filters(w, r.flate)
	w_str(w, `,"encodedBytes":`)
	w_u64(w, r.enc_len)
	w_str(w, `,"decodedBytes":`)
	w_u64(w, r.decoded)
	w_byte(w, '}')
}

@(private)
w_image :: proc(w: ^Writer, r: Image) {
	w_str(w, `{"index":`)
	w_u64(w, u64(r.index))
	w_str(w, `,"page":`)
	w_u64(w, u64(r.page))
	w_str(w, `,"objectId":{"number":`)
	w_u64(w, u64(r.obj))
	w_str(w, `,"generation":`)
	w_u64(w, u64(r.gen))
	w_str(w, `},"width":`)
	w_u64(w, u64(r.width))
	w_str(w, `,"height":`)
	w_u64(w, u64(r.height))
	w_str(w, `,"bitsPerComponent":8,"colorSpace":`)
	w_str(w, `"DeviceGray"` if r.color == .Gray else `"DeviceRGB"`)
	w_str(w, `,"filters":`)
	w_filters(w, r.flate)
	w_str(w, `,"encodedBytes":`)
	w_u64(w, r.enc_len)
	w_str(w, `,"decodedBytes":`)
	w_u64(w, r.decoded)
	w_byte(w, '}')
}

// Releases the builder with its capacity on every path and publishes one copy
// of exactly the line's length, so that the caller's delete frees what was
// allocated.
@(private)
finish :: proc(w: ^Writer) -> (line: []u8, f: Failure) {
	defer delete(w.buf)
	if w.oom {
		return nil, Failure{status = .No_Memory}
	}
	if w.over {
		return nil, limited(.Json)
	}
	out, err := make([]u8, len(w.buf), w.buf.allocator)
	if err != nil {
		return nil, Failure{status = .No_Memory}
	}
	copy(out, w.buf[:])
	return out, {}
}

@(private)
writer_open :: proc(a: mem.Allocator) -> Writer {
	w: Writer
	buf, err := make([dynamic]u8, 0, 256, a)
	w.buf = buf
	w.oom = err != nil // reported, not retried by the first append
	return w
}

// The caller owns `line` and frees it with delete(line, a).
render_validate :: proc(ins: Inspection, a: mem.Allocator) -> (line: []u8, f: Failure) {
	w := writer_open(a)
	w_str(&w, `{"schema":"noko.pdf.validate/1","valid":true,"findings":[],"pageCount":`)
	w_u64(&w, u64(ins.pages))
	w_str(&w, "}\n")
	return finish(&w)
}

render_attachments :: proc(ins: Inspection, a: mem.Allocator) -> (line: []u8, f: Failure) {
	w := writer_open(a)
	w_str(&w, `{"schema":"noko.pdf.attachments/1","attachments":[`)
	for r, k in ins.attachments {
		if k > 0 {
			w_byte(&w, ',')
		}
		w_attachment(&w, r)
	}
	w_str(&w, "]}\n")
	return finish(&w)
}

render_images :: proc(ins: Inspection, a: mem.Allocator) -> (line: []u8, f: Failure) {
	w := writer_open(a)
	w_str(&w, `{"schema":"noko.pdf.images/1","images":[`)
	for r, k in ins.images {
		if k > 0 {
			w_byte(&w, ',')
		}
		w_image(&w, r)
	}
	w_str(&w, "]}\n")
	return finish(&w)
}

// The leaf of file `index`, such as "attachment-0007.bin". Exactly 19 or 14
// bytes of ASCII derived from the index alone.
leaf_name :: proc(buf: []u8, images: bool, index: int) -> string {
	prefix := "image-" if images else "attachment-"
	n := copy(buf, prefix)
	for k := 3; k >= 0; k -= 1 {
		d := index
		for _ in 0 ..< k {
			d /= 10
		}
		buf[n] = u8('0') + u8(d % 10)
		n += 1
	}
	n += copy(buf[n:], ".bin")
	return string(buf[:n])
}

LEAF_BYTES :: 24

// File records for a committed extraction. `bytes` holds each file size.
render_files :: proc(ins: Inspection, images: bool, a: mem.Allocator) -> (line: []u8, f: Failure) {
	w := writer_open(a)
	dir := "images" if images else "attachments"
	count := len(ins.images) if images else len(ins.attachments)
	w_str(&w, `{"schema":"noko.pdf.extract-`)
	w_str(&w, "images" if images else "attachments")
	w_str(&w, `/1","files":[`)
	leaf: [LEAF_BYTES]u8
	for k in 0 ..< count {
		if k > 0 {
			w_byte(&w, ',')
		}
		w_str(&w, `{"sourceIndex":`)
		w_u64(&w, u64(k))
		w_str(&w, `,"path":"`)
		w_str(&w, dir)
		w_byte(&w, '/')
		w_str(&w, leaf_name(leaf[:], images, k))
		w_str(&w, `","bytes":`)
		if images {
			w_u64(&w, ins.images[k].decoded)
			w_str(&w, `,"image":`)
			w_image(&w, ins.images[k])
		} else {
			w_u64(&w, ins.attachments[k].decoded)
		}
		w_byte(&w, '}')
	}
	w_str(&w, "]}\n")
	return finish(&w)
}
