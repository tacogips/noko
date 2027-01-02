#+test
package pdfinspect

// Builds tiny PDF files with independently computed xref offsets. Every
// fixture is synthetic and lives only in memory or in the test directory.

import "core:fmt"

@(private = "file")
HELLO_ZLIB := [13]u8{0x78, 0x9c, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0x00, 0x06, 0x2c, 0x02, 0x15}

Fx :: struct {
	buf:  [dynamic]u8,
	off:  [64]int,
	live: [64]bool,
}

Basic :: struct {
	count:         int,
	kids_self:     bool,
	content_extra: string,
	with_image:    bool,
	image_data:    string,
	image_extra:   string,
	with_att:      bool,
	att_name:      string,
	att_flate:     bool,
	att_params:    string,
	annot:         string,
	trailer_extra: string,
	// Object 6, when there is no attachment: a body, or a stream dictionary.
	info_body:     string,
	info_stream:   bool,
	drift:         int,
	gen_fix:       int,
	len_delta:     int,
	catalog_extra: string,
	content_data:  string, // "q Q" when empty
	page_contents: string, // object 3's /Contents, "5 0 R" when empty
}

basic_default :: proc() -> Basic {
	return Basic{count = 1, image_data = "\x01\x02\x03\x04", att_name = "(a.txt)", att_params = "/Params << /Size 5 >>"}
}

fx_put :: proc(fx: ^Fx, s: string) {
	append(&fx.buf, ..transmute([]u8)s)
}

fx_obj :: proc(fx: ^Fx, num: int, body: string) {
	fx.off[num] = len(fx.buf)
	fx.live[num] = true
	fx_put(fx, fmt.tprintf("%d 0 obj\n%s\nendobj\n", num, body))
}

fx_stream :: proc(fx: ^Fx, num: int, dict: string, data: []u8, len_delta := 0) {
	fx.off[num] = len(fx.buf)
	fx.live[num] = true
	fx_put(fx, fmt.tprintf("%d 0 obj\n<< %s /Length %d >>\nstream\n", num, dict, len(data) + len_delta))
	append(&fx.buf, ..data)
	fx_put(fx, "\nendstream\nendobj\n")
}

fx_finish :: proc(fx: ^Fx, size: int, trailer_extra: string, drift, gen_fix: int) {
	xref := len(fx.buf)
	fx_put(fx, fmt.tprintf("xref\n0 %d\n", size))
	fx_put(fx, "0000000000 65535 f \n")
	for n in 1 ..< size {
		if fx.live[n] {
			off := fx.off[n]
			if n == drift {
				off += 1
			}
			g := 1 if n == gen_fix else 0
			fx_put(fx, fmt.tprintf("%010d %05d n \n", off, g))
		} else {
			fx_put(fx, "0000000000 00000 f \n")
		}
	}
	fx_put(fx, fmt.tprintf("trailer\n<< /Size %d /Root 1 0 R %s >>\nstartxref\n%d\n%%%%EOF\n", size, trailer_extra, xref))
}

// One page, optional image, optional embedded file, optional annotation.
build_basic :: proc(o: Basic) -> Fx {
	fx: Fx
	fx_put(&fx, "%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
	names := ""
	if o.with_att {
		names = fmt.tprintf(" /Names << /EmbeddedFiles << /Names [(key.txt) 6 0 R] >> >>")
	}
	fx_obj(&fx, 1, fmt.tprintf("<< /Type /Catalog /Pages 2 0 R%s %s >>", names, o.catalog_extra))
	kids := "[2 0 R]" if o.kids_self else "[3 0 R]"
	fx_obj(&fx, 2, fmt.tprintf("<< /Type /Pages /Kids %s /Count %d >>", kids, o.count))
	res := ""
	if o.with_image {
		res = " /Resources << /XObject << /Im1 4 0 R >> >>"
	}
	annots := ""
	if len(o.annot) > 0 {
		annots = " /Annots [8 0 R]"
	}
	contents := o.page_contents if o.page_contents != "" else "5 0 R"
	fx_obj(&fx, 3, fmt.tprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents %s%s%s >>", contents, res, annots))
	if o.with_image {
		img := fmt.tprintf("/Type /XObject /Subtype /Image /Width 2 /Height 2 /BitsPerComponent 8 /ColorSpace /DeviceGray%s", o.image_extra)
		fx_stream(&fx, 4, img, transmute([]u8)o.image_data)
	}
	content := o.content_data if o.content_data != "" else "q Q"
	fx_stream(&fx, 5, o.content_extra, transmute([]u8)content, o.len_delta)
	if o.with_att {
		fx_obj(&fx, 6, fmt.tprintf("<< /Type /Filespec /F %s /EF << /F 7 0 R >> >>", o.att_name))
		hello := transmute([]u8)string("hello")
		dict := fmt.tprintf("/Type /EmbeddedFile %s", o.att_params)
		if o.att_flate {
			fx_stream(&fx, 7, fmt.tprintf("%s /Filter /FlateDecode", dict), HELLO_ZLIB[:])
		} else {
			fx_stream(&fx, 7, dict, hello)
		}
	}
	if o.info_body != "" && !o.with_att {
		if o.info_stream {
			fx_stream(&fx, 6, o.info_body, transmute([]u8)string("x"))
		} else {
			fx_obj(&fx, 6, o.info_body)
		}
	}
	if len(o.annot) > 0 {
		fx_obj(&fx, 8, o.annot)
	}
	fx_finish(&fx, 9, o.trailer_extra, o.drift, o.gen_fix)
	return fx
}
