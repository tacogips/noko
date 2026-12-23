package callstep

// The one result line, built from the reopened receipt. Keys are in byte order
// and accepted text stays a JSON string even when it looks like JSON.

import "core:mem"
import "decide"

status_text :: proc "contextless" (s: decide.Status) -> string {
	switch s {
	case .None: return ""
	case .Completed: return "completed"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	case .Timed_Out: return "timed_out"
	}
	return ""
}

// The caller wipes and deletes the returned line with the same allocator.
report_line :: proc(run_id: u64, status: decide.Status, has_output: bool, output: []u8, a: mem.Allocator) -> ([]u8, bool) {
	if len(output) > MAX_OUTPUT {return nil, false}
	buf, err := make([]u8, 6 * len(output) + 128, a)
	if err != nil {return nil, false}
	number: [20]u8
	at := len(number)
	n := run_id
	for {
		at -= 1
		number[at] = u8('0' + n % 10)
		n /= 10
		if n == 0 {break}
	}
	w := Writer{out = buf}
	ok := write(&w, `{"output":`)
	if has_output {ok = ok && write_string(&w, string(output))} else {ok = ok && write(&w, "null")}
	ok = ok && write(&w, `,"sessionId":"`) && write(&w, string(number[at:])) && write(&w, `","status":"`) &&
		write(&w, status_text(status)) && write(&w, "\"}\n")
	if !ok {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
		return nil, false
	}
	// The unused tail is zero, so the slice can be released as returned.
	return buf[:w.used], true
}
