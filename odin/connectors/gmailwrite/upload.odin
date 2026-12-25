// The decisions of one resumable upload. proofs/Upload.lean proves what the
// user may be told, and tests/gmail_write/vectors prints the same table from
// this code. Pure.
package connector_gmailwrite

MAX_UPLOAD_REQUESTS :: 16

Upload :: struct {
	total, offset, requests: int,
	asking, unsure:          bool,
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
		n.offset, n.asking = e.have, false
		if !again {return n, stop}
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
