#+build darwin
package main

// Replays model inputs through the public production decisions. stdin holds one
// command per line: op staleVer staleRev sourceOk bound cred good dt. Each
// output line is the observed state. No expected value is ever read.

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import ta "../../../odin/taskattempt"

State :: struct {
	ver, rev, fence, generation, expiry, now, writes: u64,
}

live :: proc(s: ^State, stale_ver, stale_rev, bound, cred: bool) -> ta.Live_Facts {
	return {
		version = s.ver, expected_version = s.ver - (1 if stale_ver else 0),
		revision = s.rev, expected_revision = s.rev - (1 if stale_rev else 0),
		bound = bound, leased = s.rev == 4, credential = cred, running = true,
		now = s.now, expiry = s.expiry,
	}
}

receipt :: proc(s: ^State, revision: u64, stale_rev, bound, cred, same: bool) -> ta.Reason {
	return ta.retry_decide(ta.Retry_Facts{
		revision = revision - (1 if stale_rev else 0), expected_revision = revision,
		complete = s.rev == 5, bound = bound, credential = cred, payload = same,
		now = s.now, expiry = s.expiry,
	})
}

apply :: proc(s: ^State, op: string, f: []bool) -> ta.Reason {
	stale_ver, stale_rev, source_ok, bound, cred, good := f[0], f[1], f[2], f[3], f[4], f[5]
	switch op {
	case "claim":
		c := ta.claim_decide(ta.Claim_Facts{
			version = s.ver, expected_version = s.ver - (1 if stale_ver else 0),
			revision = s.rev, expected_revision = s.rev - (1 if stale_rev else 0),
			waiting = s.rev == 3, source_ok = source_ok, consumed = s.rev > 3,
			generation = s.generation, fence = s.fence, now = s.now,
		})
		if c.reason == .None {
			s.ver, s.rev, s.fence, s.expiry = s.ver + 1, 4, c.fence, c.expiry
			s.generation = c.generation
			s.writes += 1
		}
		return c.reason
	case "beat":
		b := ta.beat_decide(live(s, stale_ver, stale_rev, bound, cred))
		if b.reason == .None && b.changed {
			s.expiry = b.expiry
			s.ver += 1
			s.writes += 1
		}
		return b.reason
	case "settle":
		if s.rev == 5 {return receipt(s, 4, stale_rev, bound, cred, true)}
		d := ta.settle_decide(live(s, stale_ver, stale_rev, bound, cred), good, s.fence)
		if d.reason == .None {
			s.ver, s.rev, s.fence = s.ver + 1, 5, d.fence
			s.writes += 1
		}
		return d.reason
	case "replay":
		return receipt(s, 5, stale_rev, bound, cred, good)
	}
	s.ver += 1
	return .None
}

main :: proc() {
	input: [64 * 1024]u8
	total := 0
	for total < len(input) {
		n := posix.read(posix.FD(0), raw_data(input[total:]), uint(len(input) - total))
		if n <= 0 {break}
		total += int(n)
	}
	s := State{ver = 3, rev = 3, fence = 1, generation = 1, now = 1000}
	text := string(input[:total])
	for line in strings.split_lines_iterator(&text) {
		words := strings.fields(line, context.temp_allocator)
		if len(words) != 8 {continue}
		flags: [6]bool
		for i in 0 ..< 6 {flags[i] = words[i + 1] == "1"}
		dt, ok := strconv.parse_u64(words[7])
		if !ok {return}
		s.now += dt
		reason := apply(&s, words[0], flags[:])
		fmt.println(reason, s.ver, s.rev, s.fence, s.generation, s.expiry, s.now, s.writes)
	}
}
