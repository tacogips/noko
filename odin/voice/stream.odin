package voice

// The capture protocol: one JSON header line, then frames made of a little
// endian u32 byte count and that many bytes of s16le samples. The decoder
// accepts any fragmentation and never looks past what it has consumed.

import "core:mem"

MAX_HEADER_BYTES :: 4096
MAX_FRAME_BYTES :: 1048576
READ_SAMPLES :: 1600

Stream_Phase :: enum u8 {
	Header,
	Prefix,
	Payload,
	Failed,
}

Stream_Event :: enum u8 {
	More,
	Admitted,
	Frame,
	Bad_Header,
	Bad_Length,
}

Stream :: struct {
	phase:      Stream_Phase,
	header:     [MAX_HEADER_BYTES]u8,
	header_len: int,
	prefix:     [4]u8,
	prefix_len: int,
	want, have: int,
	payload:    []u8,
	allocator:  mem.Allocator,
}

frame_length_ok :: proc(n: u32) -> bool {
	when VOICE_MUTANT == "odd_length" {
		return n >= 1 && n <= MAX_FRAME_BYTES
	} else {
		return n >= 2 && n <= MAX_FRAME_BYTES && n % 2 == 0
	}
}

stream_init :: proc(s: ^Stream, allocator := context.allocator) -> bool {
	s^ = {}
	payload, err := make([]u8, MAX_FRAME_BYTES, allocator)
	if err != nil {return false}
	s.payload = payload
	s.allocator = allocator
	return true
}

stream_destroy :: proc(s: ^Stream) {
	if s.payload != nil {delete(s.payload, s.allocator)}
	s^ = {}
}

// Consumes a prefix of chunk and stops after at most one event. After a Frame
// event the payload stays valid until the next call.
stream_feed :: proc(s: ^Stream, chunk: []u8) -> (used: int, event: Stream_Event) {
	for used < len(chunk) {
		switch s.phase {
		case .Header:
			b := chunk[used]
			used += 1
			if b == '\n' {
				if !header_ok(s.header[:s.header_len]) {
					s.phase = .Failed
					return used, .Bad_Header
				}
				s.phase = .Prefix
				return used, .Admitted
			}
			s.header[s.header_len] = b
			s.header_len += 1
			// The newline must fit within the header bound.
			if s.header_len >= MAX_HEADER_BYTES {
				s.phase = .Failed
				return used, .Bad_Header
			}
		case .Prefix:
			s.prefix[s.prefix_len] = chunk[used]
			s.prefix_len += 1
			used += 1
			if s.prefix_len == 4 {
				n := u32(s.prefix[0]) | u32(s.prefix[1]) << 8 | u32(s.prefix[2]) << 16 | u32(s.prefix[3]) << 24
				s.prefix_len = 0
				if !frame_length_ok(n) {
					s.phase = .Failed
					return used, .Bad_Length
				}
				s.want, s.have = int(n), 0
				s.phase = .Payload
			}
		case .Payload:
			n := min(s.want - s.have, len(chunk) - used)
			copy(s.payload[s.have:], chunk[used:used + n])
			s.have += n
			used += n
			if s.have == s.want {
				s.phase = .Prefix
				// The delivery mutants act on the maximum frame only, so that
				// they prove the maximum is delivered and not just admitted.
				when VOICE_MUTANT == "lost_frame" {
					if s.want == MAX_FRAME_BYTES {return used, .More}
				}
				return used, .Frame
			}
		case .Failed:
			return used, .Bad_Length
		}
	}
	return used, .More
}

// True only at a frame boundary after an admitted header.
stream_at_boundary :: proc(s: ^Stream) -> bool {
	return s.phase == .Prefix && s.prefix_len == 0
}

// Copies samples of the current frame starting at sample `from`.
stream_samples :: proc(s: ^Stream, from: int, out: []i16) -> int {
	total := s.want / 2
	when VOICE_MUTANT == "short_frame" {
		if s.want == MAX_FRAME_BYTES {total -= 1}
	}
	n := max(min(len(out), total - from), 0)
	for k in 0 ..< n {
		at := (from + k) * 2
		out[k] = i16(u16(s.payload[at]) | u16(s.payload[at + 1]) << 8)
	}
	return n
}

// Why a capture ended.
Stop :: enum u8 {
	Clean_End,
	Cancelled,
	Partial_End,
	Corrupt,
	Read_Failed,
	Child_Failed,
}

// Delivered samples are flushed only after a clean end or an explicit stop.
stop_flushes :: proc(stop: Stop) -> bool {
	return stop == .Clean_End || stop == .Cancelled
}

// What the parent owns for one spawned helper.
Ownership :: struct {
	spawned, reaped, stdout_open, stderr_open: bool,
}

Release :: enum u8 {
	Close_Stdout,
	Close_Stderr,
	Reap,
}

// The releases still owed. The adapter performs exactly these.
release_plan :: proc(o: Ownership) -> (plan: bit_set[Release]) {
	if o.stdout_open {plan += {.Close_Stdout}}
	when VOICE_MUTANT != "missing_stderr_close" {
		if o.stderr_open {plan += {.Close_Stderr}}
	}
	when VOICE_MUTANT != "missing_reap" {
		if o.spawned && !o.reaped {plan += {.Reap}}
	}
	return
}
