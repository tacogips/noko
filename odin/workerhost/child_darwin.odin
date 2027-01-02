package workerhost

import "core:fmt"
import "core:sys/posix"
import placement "../placement"

// The private worker entry. It runs only under a controller that gave it null
// standard streams, a command pipe on 3, a reply pipe on 4 and the locked lifetime
// file on 5. A bare invocation is rejected before any work. The child classifies
// one staged document header and exits when told to stop, when the pipe closes or
// when its deadline plus a short grace has passed.

@(private)
CHILD_GRACE_MS :: 2000

// Waits for one complete frame. False on timeout, end of file or a malformed frame.
@(private)
read_one :: proc(r: ^Reader, out: []u8, timeout_ms: int) -> (int, bool) {
	start := now_ms()
	for {
		n, st := reader_take(r, out)
		if st == .Frame {return n, true}
		if st == .Bad {return 0, false}
		now := now_ms()
		if now < start || now - start >= u64(timeout_ms) {return 0, false}
		elapsed := int(now - start)
		status := pump(r, min(100, timeout_ms - elapsed))
		if status == .Eof || status == .Bad {
			// Bytes that arrived before the close are still a frame.
			n2, st2 := reader_take(r, out)
			if st2 == .Frame {return n2, true}
			return 0, false
		}
	}
}

@(private)
reply :: proc(text: string) -> bool {
	return send_frame(4, transmute([]u8)text)
}

@(private)
ids_of :: proc(frame: []u8, verb: string) -> (gen: u32, attempt: u8, ok: bool) {
	t := Tokens{text = string(frame)}
	head: string
	for t.pos < len(t.text) && t.text[t.pos] != ' ' {t.pos += 1}
	head = t.text[:t.pos]
	if t.pos < len(t.text) {t.pos += 1}
	if head != verb {return 0, 0, false}
	v, good := next_pair(&t, "gen")
	if !good {return 0, 0, false}
	g, gok := number(v, u64(max(u32)))
	v, good = next_pair(&t, "attempt")
	if !good || !gok {return 0, 0, false}
	a, aok := number(v, placement.MAX_ATTEMPTS)
	if !aok || t.pos < len(t.text) {return 0, 0, false}
	return u32(g), u8(a), true
}

child_main :: proc() -> int {
	if !entry_is_private() {return 2}
	private_umask()
	ignore_sigpipe()
	self, pinned := pin_image()
	if !pinned {return 2}
	r := Reader {
		fd = 3,
	}
	frame: [MAX_FRAME]u8

	// The launch challenge. One HELLO, bound to this parent, slot, epoch and image.
	n, got := read_one(&r, frame[:], 2000)
	if !got {return 2}
	hello := Tokens{text = string(frame[:n])}
	for hello.pos < len(hello.text) && hello.text[hello.pos] != ' ' {hello.pos += 1}
	if hello.text[:hello.pos] != "HELLO" {return 2}
	hello.pos += 1
	nonce_text, ok1 := next_pair(&hello, "nonce")
	slot_text, ok2 := next_pair(&hello, "slot")
	epoch_text, ok3 := next_pair(&hello, "epoch")
	image_text, ok4 := next_pair(&hello, "image")
	parent_text, ok5 := next_pair(&hello, "parent")
	if !(ok1 && ok2 && ok3 && ok4 && ok5) || hello.pos < len(hello.text) {return 2}
	nonce: [16]u8
	image: placement.Digest
	slot, ok6 := number(slot_text, placement.SLOTS - 1)
	epoch, ok7 := number(epoch_text, u64(max(u32)))
	parent, ok8 := number(parent_text, u64(max(i32)))
	if !(ok6 && ok7 && ok8) || !unhex(transmute([]u8)nonce_text, nonce[:]) || !unhex(transmute([]u8)image_text, image[:]) {return 2}
	if image != self.sha || i32(parent) != i32(c_getppid()) {return 2}

	// Limits first, then the facts the parent will verify.
	if !apply_limits() {return 2}
	facts: Facts
	observe(&facts)
	fds: [64]u8
	for is_open, i in facts.fds {
		fds[i] = '0'
		if is_open {fds[i] = '1'}
	}
	hex_image := hex_digest(self.sha)
	hex_nonce: [32]u8
	hex_into(hex_nonce[:], nonce[:])
	buf: [1024]u8
	hi := fmt.bprintf(buf[:], "HI nonce=%s pid=%d ppid=%d env=%d cpu=%d nofile=%d fsize=%d core=%d image=%s fds=%s",
		string(hex_nonce[:]), facts.pid, facts.ppid, facts.env, facts.cpu, facts.nofile, facts.fsize, facts.core, string(hex_image[:]), string(fds[:]))
	if !reply(hi) {return 1}

	slot_fd := i32(posix.open(".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	st: posix.stat_t
	if slot_fd < 0 {return 2}
	defer _ = c_close(slot_fd)
	if posix.fstat(posix.FD(slot_fd), &st) != .OK || !private_dir(st) {return 2}

	accepted: Dispatch
	accepted_bytes: [MAX_FRAME]u8
	accepted_len := 0
	head: [MAX_HEAD]u8
	phase := 0 // 0 waiting, 1 ready, 2 result sent
	result_msg: [256]u8
	result_len := 0
	started := now_ms()
	if started > max(u64) - placement.ATTEMPT_MS - CHILD_GRACE_MS {
		return 2
	}
	deadline := started + placement.ATTEMPT_MS + CHILD_GRACE_MS

	for {
		if now_ms() > deadline {return 1}
		size, ok := read_one(&r, frame[:], 250)
		if !ok {
			// A quiet pipe is not an error. A closed or malformed one ends the worker.
			if r.n == 0 && pump_alive(&r) {continue}
			return 1
		}
		msg := frame[:size]
		switch {
		case size >= 3 && string(msg[:3]) == "D1 ":
			d, valid := decode_dispatch(msg)
			if !valid {return 2}
			if phase != 0 {
				// A repeated delivery returns the recorded answer and never runs again.
				if accepted_len == size && string(accepted_bytes[:size]) == string(msg) {
					if phase == 1 {
						out := fmt.bprintf(buf[:], "READY gen=%d attempt=%d", accepted.b.gen, accepted.b.attempt)
						if !reply(out) {return 1}
					} else if !reply(string(result_msg[:result_len])) {
						return 1
					}
					continue
				}
				return 2
			}
			if d.image != self.sha || u64(d.b.slot) != slot || u64(d.b.epoch) != epoch ||
			   d.b.deadline > max(u64) - CHILD_GRACE_MS || now_ms() >= d.b.deadline {return 2}
			dir_name: [48]u8
			in_dir := open_private_dir(slot_fd, attempt_dir("in", d.b, dir_name[:]), false)
			if in_dir < 0 {return 2}
			xfer := read_file_at(in_dir, "input", d.length, d.sha, head[:])
			_ = c_close(in_dir)
			if xfer != .Ok {
				out := fmt.bprintf(buf[:], "BAD gen=%d attempt=%d transfer=%v", d.b.gen, d.b.attempt, xfer)
				_ = reply(out)
				return 1
			}
			accepted = d
			copy(accepted_bytes[:], msg)
			accepted_len = size
			deadline = d.b.deadline + CHILD_GRACE_MS
			phase = 1
			out := fmt.bprintf(buf[:], "READY gen=%d attempt=%d", d.b.gen, d.b.attempt)
			if !reply(out) {return 1}
		case size >= 3 && string(msg[:3]) == "GO ":
			gen, attempt, valid := ids_of(msg, "GO")
			if !valid || phase == 0 || gen != accepted.b.gen || attempt != accepted.b.attempt {return 2}
			if phase == 2 {
				// A duplicate go never executes twice.
				if !reply(string(result_msg[:result_len])) {return 1}
				continue
			}
			text_buf: [MAX_RESULT]u8
			now := now_ms()
			if now < started || now >= accepted.b.deadline {return 1}
			text, _ := classify(accepted.name[:accepted.name_len], head[:accepted.length], text_buf[:])
			out_name: [48]u8
			out_dir := open_private_dir(slot_fd, attempt_dir("out", accepted.b, out_name[:]), true)
			if out_dir < 0 {return 2}
			wrote := write_file_at(out_dir, "result", ".tmp-result", text)
			_ = c_close(out_dir)
			if wrote != .Ok {return 1}
			digest := sha256(text)
			hex := hex_digest(digest)
			msg_text := fmt.bprintf(result_msg[:], "RESULT gen=%d attempt=%d len=%d sha=%s", accepted.b.gen, accepted.b.attempt, len(text), string(hex[:]))
			result_len = len(msg_text)
			phase = 2
			if !reply(msg_text) {return 1}
		case size >= 4 && string(msg[:4]) == "ACK ":
			// The receipt is durable at the parent. Nothing more to do before the stop.
		case size == 4 && string(msg) == "STOP":
			_ = reply("BYE")
			return 0
		case:
			return 2
		}
	}
}

// True while the command pipe has not reached end of file.
@(private)
pump_alive :: proc(r: ^Reader) -> bool {
	st := pump(r, 0)
	return st != .Eof && st != .Bad
}
