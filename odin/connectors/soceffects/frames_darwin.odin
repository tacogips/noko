package soc_effects

import "core:mem"
import "core:time"
import "core:unicode/utf8"
import transport "../transport"

Frame_Status :: enum u8 {Invalid, Exhausted, Ended, Dropped, Unopened, Refused, Cancelled}
Frame_Consumer :: #type proc(user: rawptr, frame: []u8) -> bool

@(private)
Framer :: struct {
	ctx: ^Context,
	auth: Authorization,
	user: rawptr,
	consume: Frame_Consumer,
	buffer: []u8,
	used, count, max_frames: int,
	result: Frame_Status,
}

@(private)
frame_bytes :: proc(user: rawptr, data: []u8) -> transport.Stream_Action {
	f := cast(^Framer)user
	for byte in data {
		if byte != '\n' {
			if f.used >= len(f.buffer) {
				f.result = .Invalid
				return .Stop
			}
			f.buffer[f.used] = byte
			f.used += 1
			continue
		}
		n := f.used
		f.used = 0
		if n > 0 && f.buffer[n-1] == '\r' {n -= 1}
		if n == 0 {continue}
		if n == len(f.buffer) || !utf8.valid_string(string(f.buffer[:n])) {
			f.result = .Invalid
			return .Stop
		}
		if !allowed(f.ctx, f.auth) {f.result = .Cancelled; return .Stop}
		if !f.consume(f.user, f.buffer[:n]) {f.result = .Refused; return .Stop}
		f.count += 1
		if f.count == f.max_frames {f.result = .Exhausted; return .Stop}
	}
	return .Continue
}

// Reads a connection's complete LF or CRLF frames. Each connection has its
// own buffer, so fragments can never be joined across a reconnect.
read_frames :: proc(ctx: ^Context, access: Access, wire: ^Wire, frame_bytes_limit, events: int,
                    user: rawptr, consume: Frame_Consumer, allocator: mem.Allocator) -> (int, Frame_Status) {
	if wire == nil || wire.method != .GET || wire.file != nil || len(wire.body) != 0 ||
	   events < 1 || events > 1000 || frame_bytes_limit < 1 || frame_bytes_limit > 1024*1024 ||
	   consume == nil {return 0, .Invalid}
	checked := wire^
	checked.streamed = true
	if checked.limits.body == 0 {checked.limits.body = 1024 * 1024 * 1024}
	if checked.limits.total == 0 {checked.limits.total = transport.MAX_TOTAL}
	digest, valid := wire_digest(&checked)
	if !valid {return 0, .Invalid}
	auth := Authorization{point = .Read, access = access, http_authority = wire.authority,
		http_target = wire.target, method = wire.method, wire = digest}
	if !allowed(ctx, auth) {return 0, .Refused}
	buf, err := make([]u8, frame_bytes_limit + 1, allocator)
	if err != nil {return 0, .Refused}
	defer delete(buf, allocator)
	defer mem.zero_explicit(raw_data(buf), len(buf))
	auth.point, auth.purpose = .Publish, .Read
	framer := Framer{ctx = ctx, auth = auth, user = user, consume = consume, buffer = buf,
		max_frames = events, result = .Ended}
	client: Session
	defer transport.client_close(&client.client)
	auth.point, auth.purpose = .Read, .Invalid
	reply, failure, sent := exchange(ctx, auth, &checked, digest, allocator, &client, nil, frame_bytes, &framer)
	defer transport.response_destroy(&reply)
	if framer.result != .Ended {return framer.count, framer.result}
	if !live(ctx) {return framer.count, .Cancelled}
	status := reply.status if reply.status != 0 else failure.status
	if status != 0 && status != 200 {return framer.count, .Refused}
	if !sent || status == 0 {return framer.count, .Unopened}
	if failure.code != .None || framer.used != 0 {return framer.count, .Dropped}
	return framer.count, .Ended
}

// Foreground wait shared by status polls and stream reconnection. Time spent
// waiting consumes the same monotonic deadline as the next provider request.
wait_live :: proc(ctx: ^Context, delay: time.Duration) -> bool {
	if delay < 0 || delay > 60*time.Second || !live(ctx) {return false}
	until := time.tick_add(time.tick_now(), delay)
	for live(ctx) {
		left := time.tick_diff(time.tick_now(), until)
		if left <= 0 {return true}
		remaining := time.tick_diff(time.tick_now(), ctx.deadline)
		if remaining <= 0 {return false}
		time.sleep(min(left, remaining, 10*time.Millisecond))
	}
	return false
}

// X's foreground stream keeps one overall deadline across distinct
// connections. The saved-run adapter must refuse resume before entering here.
read_reconnecting_frames :: proc(ctx: ^Context, access: Access, wire: ^Wire, frame_limit, events: int,
                                  user: rawptr, consume: Frame_Consumer, allocator: mem.Allocator) -> (int, Frame_Status) {
	if access.family != .X || events < 1 || events > 1000 {return 0, .Invalid}
	count, failures := 0, 0
	opened := false
	for count < events {
		n, result := read_frames(ctx, access, wire, frame_limit, events-count, user, consume, allocator)
		count += n
		switch result {
		case .Ended, .Dropped:
			opened = true
			if n > 0 {failures = 0}
		case .Unopened:
			if !opened {return count, result}
		case .Invalid, .Exhausted, .Refused, .Cancelled:
			return count, result
		}
		failures += 1
		if failures == 5 {return count, result}
		wait := min(time.Second * time.Duration(1 << u32(failures - 1)), 30*time.Second)
		if !wait_live(ctx, wait) {return count, .Cancelled}
	}
	return count, .Exhausted
}
