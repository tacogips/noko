// Result and error rendering for `noko storage`.
// See docs/migration/noko-storage-soko.md. Success is structured text, except get which is
// the exact object bytes. Failures are one stable slug with no path, payload or provider text.
package storagecli

import storage "../storage"

// Output is bounded by the frame cap, so one page never exceeds a few hundred KiB.
OUT_MAX :: storage.FRAME_MAX

Out :: struct {
	buf: [dynamic]u8,
	bad: bool,
}

out_destroy :: proc(o: ^Out) {
	delete(o.buf)
	o^ = {}
}

out_bytes :: proc(o: ^Out, data: []u8) {
	if o.bad {
		return
	}
	if len(data) > OUT_MAX - len(o.buf) {
		o.bad = true
		return
	}
	if _, err := append(&o.buf, ..data); err != nil {
		o.bad = true
	}
}

out_text :: proc(o: ^Out, s: string) {
	out_bytes(o, transmute([]u8)s)
}

out_u64 :: proc(o: ^Out, v: u64) {
	digits: [20]u8
	i := len(digits)
	n := v
	for {
		i -= 1
		digits[i] = u8('0') + u8(n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	out_bytes(o, digits[i:])
}

// Renders a validated success reply for every verb but get.
render_reply :: proc(o: ^Out, verb: storage.Verb, rep: storage.Reply) {
	switch verb {
	case .Put, .Head:
		out_u64(o, rep.size)
		out_text(o, "\t")
		out_text(o, rep.etag)
		out_text(o, "\n")
	case .Get:
		out_bytes(o, rep.data)
	case .List:
		for e in rep.entries {
			out_text(o, e.key)
			out_text(o, "\t")
			out_u64(o, e.size)
			out_text(o, "\t")
			out_text(o, e.etag)
			out_text(o, "\n")
		}
		if len(rep.next) != 0 {
			out_text(o, "next\t")
			out_text(o, rep.next)
			out_text(o, "\n")
		}
	case .Delete:
		out_text(o, "ok\n")
	}
}

// One line on stderr. A cause appears only for cleanup failure and unknown mutation.
render_failure :: proc(o: ^Out, f: Failure) {
	out_text(o, "noko: error: storage ")
	out_text(o, storage.status_slug(f.status))
	if f.cause != .Ok {
		out_text(o, " after ")
		out_text(o, storage.status_slug(f.cause))
	}
	out_text(o, "\n")
}

WRITE_ERROR :: "noko: error: writing the result failed\n"
