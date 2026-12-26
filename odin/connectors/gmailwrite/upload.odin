// The decisions of one resumable upload. proofs/Upload.lean proves what the
// user may be told, and tests/gmail_write/vectors prints the same table from
// this code. Pure.
package connector_gmailwrite

MAX_UPLOAD_REQUESTS :: 16
// Complete answers in a row without a new byte that end an upload.
MAX_UPLOAD_STALLS :: 3
// How often the bytes of the message may leave, counted over every piece.
MAX_UPLOAD_COPIES :: 3

Upload :: struct {
	total, offset, requests: int,
	asking, unsure:          bool,
	stalls:                  int, // complete answers without a new byte since the last one
}

// What one upload has dispatched to Gmail: every request, the opening one and
// each repeat after a 401 included, and the bytes of the message in them. total
// is the length of the message.
Upload_Budget :: struct {
	requests, bytes, total: int,
}

// The budget with one more dispatch of mime bytes of the message; false, and b
// as it is, when that would pass MAX_UPLOAD_REQUESTS requests or
// MAX_UPLOAD_COPIES copies of the message.
budget_admit :: proc "contextless" (b: Upload_Budget, mime: int) -> (Upload_Budget, bool) {
	if b.requests >= MAX_UPLOAD_REQUESTS || b.total < 0 || b.total > max(int) / MAX_UPLOAD_COPIES {return b, false}
	limit := MAX_UPLOAD_COPIES * b.total
	if mime < 0 || b.bytes < 0 || b.bytes > limit || mime > limit - b.bytes {return b, false}
	n := b
	n.requests += 1
	n.bytes += mime
	return n, true
}

Upload_Kind :: enum u8 {
	Done,
	Incomplete,
	Refused,
	Lost,
	Unsent,
}

Upload_Event :: struct {
	kind: Upload_Kind,
	have: int, // bytes Gmail holds, only for Incomplete
}

Upload_Step :: enum u8 {
	Send,
	Ask,
	Accepted,
	Refused,
	Unknown,
}

// unsure is never cleared: once a piece may have finished the mail, a later
// refusal does not show that nothing was sent.
upload_next :: proc "contextless" (u: Upload, e: Upload_Event) -> (Upload, Upload_Step) {
	n := u
	again := u.requests < MAX_UPLOAD_REQUESTS
	stop := Upload_Step.Unknown if u.unsure else Upload_Step.Refused
	switch e.kind {
	case .Done:
		return n, .Accepted
	case .Refused:
		return n, stop
	case .Incomplete:
		if e.have < u.offset || e.have >= u.total {return n, .Unknown}
		n.stalls = u.stalls + 1 if e.have == u.offset else 0
		n.offset, n.asking = e.have, false
		if !again || n.stalls >= MAX_UPLOAD_STALLS {return n, stop}
		n.requests += 1
		return n, .Send
	case .Lost:
		when MUTANT != "loss_forgotten" {
			n.unsure = true
		}
		n.asking = true
		if !again {return n, .Unknown}
		n.requests += 1
		return n, .Ask
	case .Unsent:
		if !again {return n, stop}
		n.requests += 1
		return n, .Ask if n.asking else .Send
	}
	return n, .Unknown
}

// Whether a cancel seen after an answer may decide the outcome. It may only when
// the upload would go on: a finished upload keeps the verdict of upload_next,
// which is Unknown when the answer itself leaves it open. unknown is what a
// cancel then reports.
upload_cancel :: proc "contextless" (u: Upload, step: Upload_Step, last_unknown: bool) -> (cancels, unknown: bool) {
	if step != .Send && step != .Ask {return false, false}
	return true, u.unsure || last_unknown
}
