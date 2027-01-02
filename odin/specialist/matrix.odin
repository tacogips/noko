package specialist

// Pure decisions of the Matrix intake and delivery of `specialist serve`. No
// clock, no store and no allocation: the host passes every value in.
// See docs/migration/noko-matrix.md.

import "core:strings"

Matrix_Route :: enum u8 {
	Work,
	Status,
	Cancel,
}

// The next white-space separated word of rest, or "".
@(private = "file")
next_word :: proc(rest: ^string) -> string {
	rest^ = strings.trim_left_space(rest^)
	end := strings.index_any(rest^, " \t\r\n\v\f")
	if end < 0 {end = len(rest^)}
	word := rest^[:end]
	rest^ = rest^[end:]
	return word
}

// ASCII case is ignored; word must be lower case.
@(private = "file")
word_is :: proc(word, lower: string) -> bool {
	if len(word) != len(lower) {return false}
	for i in 0 ..< len(word) {
		c := word[i]
		if c >= 'A' && c <= 'Z' {c += 'a' - 'A'}
		if c != lower[i] {return false}
	}
	return true
}

// The first word decides.
matrix_route :: proc(body: string) -> Matrix_Route {
	rest := body
	word := next_word(&rest)
	if word_is(word, "/status") {return .Status}
	if word_is(word, "/cancel") {return .Cancel}
	return .Work
}

matrix_route_name :: proc(route: Matrix_Route) -> string {
	switch route {
	case .Work:
		return "work"
	case .Status:
		return "status"
	case .Cancel:
		return "cancel"
	}
	return "work"
}

// The second word, or "". Borrowed from body.
matrix_cancel_target :: proc(body: string) -> string {
	rest := body
	_ = next_word(&rest)
	return next_word(&rest)
}

// has_* says whether a position is stored now and was stored at the request.
matrix_page_admit :: proc(has_now, had_then, equal: bool) -> bool {
	return has_now == had_then && (!has_now || equal)
}

RESEND_WINDOW_S :: 1200
BACKOFF_MAX_MS :: 60_000

Send_Outcome :: enum u8 {
	Sent, // receipt received
	Retry, // certainly not posted, or a retryable status
	Refused, // permanent status, or a row that can never be sent
	Halt, // the service cannot go on: 401, or the address is refused
	Unknown, // it may have been posted
}

Send_Next :: enum u8 {
	Delivered,
	Retry,
	Permanent,
	Uncertain,
}

// has_first: an earlier attempt had an unknown result. The first such attempt
// began age_s seconds ago.
matrix_send_admit :: proc(has_first: bool, age_s: i64) -> bool {
	return !has_first || age_s < RESEND_WINDOW_S
}

// was_unknown: an attempt before this one had an unknown result or never
// settled. age_s is measured from the start of the first attempt that counts,
// which is this one if !was_unknown. keep_first keeps that time for the next
// attempt. A known failure says nothing about an earlier unknown attempt, so it
// never restarts the window.
matrix_send_next :: proc(outcome: Send_Outcome, age_s: i64, was_unknown: bool) -> (next: Send_Next, keep_first: bool) {
	switch outcome {
	case .Sent:
		return .Delivered, false
	case .Refused:
		return .Permanent, false
	case .Retry, .Halt:
		if !was_unknown {return .Retry, false}
	case .Unknown:
	}
	if age_s < RESEND_WINDOW_S {return .Retry, true}
	return .Uncertain, false
}

matrix_settle_admit :: proc(delivering, generation_matches: bool) -> bool {
	return delivering && generation_matches
}

// retry_after_s is the server's wait in seconds, negative if it gave none.
// failures counts the consecutive unsuccessful calls, from 1.
matrix_backoff_ms :: proc(failures: int, retry_after_s: i64) -> i64 {
	if retry_after_s >= 0 {return clamp(retry_after_s, 1, BACKOFF_MAX_MS / 1000) * 1000}
	shift := uint(clamp(failures, 1, 7) - 1)
	return min(i64(1000) << shift, BACKOFF_MAX_MS)
}
