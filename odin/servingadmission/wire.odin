package servingadmission

// Output line formatters. Each writes into a caller buffer and returns the
// length, or 0 when the text does not fit or does not apply.

@(private)
Writer :: struct {
	buf: []u8,
	at:  int,
	ok:  bool,
}

@(private)
w_text :: proc "contextless" (w: ^Writer, text: string) {
	if !w.ok || w.at + len(text) > len(w.buf) {
		w.ok = false
		return
	}
	copy(w.buf[w.at:], text)
	w.at += len(text)
}

@(private)
w_u64 :: proc "contextless" (w: ^Writer, v: u64) {
	digits: [20]u8
	i := len(digits)
	x := v
	for {
		i -= 1
		digits[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	w_text(w, string(digits[i:]))
}

@(private)
w_done :: proc "contextless" (w: ^Writer) -> int {
	return w.at if w.ok else 0
}

// "ACK G R STATE RUNNING QUEUED\n". Zero for an effect without an ACK.
format_ack :: proc "contextless" (buf: []u8, g: u64, e: Control_Effect) -> int {
	if e.outcome != .Ack { return 0 }
	name := "CLOSED"
	switch e.state {
	case .Closed:  name = "CLOSED"
	case .Expired: name = "EXPIRED"
	case .Open:    name = "OPEN"
	}
	w := Writer{buf = buf, ok = true}
	w_text(&w, "ACK ")
	w_u64(&w, g)
	w_text(&w, " ")
	w_u64(&w, e.request)
	w_text(&w, " ")
	w_text(&w, name)
	w_text(&w, " ")
	w_u64(&w, u64(e.running))
	w_text(&w, " ")
	w_u64(&w, u64(e.queued))
	w_text(&w, "\n")
	return w_done(&w)
}

// "QUEUED G K\n".
format_queued :: proc "contextless" (buf: []u8, g, k: u64) -> int {
	w := Writer{buf = buf, ok = true}
	w_text(&w, "QUEUED ")
	w_u64(&w, g)
	w_text(&w, " ")
	w_u64(&w, k)
	w_text(&w, "\n")
	return w_done(&w)
}

// "READY G PORT\n". Zero for a port outside 1 to 65535.
format_ready :: proc "contextless" (buf: []u8, g: u64, port: int) -> int {
	if port < 1 || port > 65535 { return 0 }
	w := Writer{buf = buf, ok = true}
	w_text(&w, "READY ")
	w_u64(&w, g)
	w_text(&w, " ")
	w_u64(&w, u64(port))
	w_text(&w, "\n")
	return w_done(&w)
}
