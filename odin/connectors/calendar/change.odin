// The change protocol: what to do after one send of a request that changes a
// calendar. Pure. change.qnt models it and replay/ runs its traces through
// change_next.
package connector_calendar

MAX_RETRIES :: 3
MAX_WAIT_SECONDS :: 60

Evidence_Kind :: enum u8 {
	Lost, // the zero value is the unsafe case
	Not_Sent,
	Answered,
}

Evidence :: struct {
	kind:         Evidence_Kind,
	transient:    bool, // Not_Sent: resolution or connect
	status:       int,
	readable:     bool, // the whole answer arrived
	rate_limited: bool, // 403: every reason is a rate limit
	retry_after:  i64, // seconds, -1 absent, max(i64) unreadable
}

Change :: struct {
	retries: int,
	renewed: bool,
}

Outcome :: enum u8 {
	Unknown,
	Applied,
	Applied_Unread,
	Refused,
	Rate_Limited,
	Not_Sent,
	Unauthorized,
}

Step_Kind :: enum u8 {
	Done,
	Wait,
	Renew,
}

Step :: struct {
	kind:    Step_Kind,
	wait_ms: i64,
	outcome: Outcome, // Done only
}

@(private)
done :: proc "contextless" (outcome: Outcome) -> Step {
	return {kind = .Done, outcome = outcome}
}

// The wait before retry number n, which is 1 to MAX_RETRIES.
@(private)
backoff_ms :: proc "contextless" (n: int) -> i64 {
	return 500 << uint(n - 1)
}

change_next :: proc(c: ^Change, e: Evidence) -> Step {
	e := e
	when MUTANT == "replay_unknown" {
		if e.kind == .Lost {e = {kind = .Not_Sent, transient = true}}
	}
	switch e.kind {
	case .Lost:
		return done(.Unknown)
	case .Not_Sent:
		if e.transient && c.retries < MAX_RETRIES {
			c.retries += 1
			return {kind = .Wait, wait_ms = backoff_ms(c.retries)}
		}
		return done(.Not_Sent)
	case .Answered:
	}
	if e.status >= 200 && e.status < 300 {return done(e.readable ? .Applied : .Applied_Unread)}
	if e.status >= 500 || e.status < 200 {return done(.Unknown)}
	if e.status == 401 {
		renewed := c.renewed
		when MUTANT == "renew_forever" {
			renewed = false
		}
		if renewed {return done(.Unauthorized)}
		c.renewed = true
		return {kind = .Renew}
	}
	if e.status == 429 || (e.status == 403 && e.rate_limited) {
		// An answer that did not arrive whole can have lost the delay Google asked
		// for, so a 429 of that kind is not sent again.
		if e.status == 429 && !e.readable {return done(.Rate_Limited)}
		if e.retry_after > MAX_WAIT_SECONDS || c.retries >= MAX_RETRIES {return done(.Rate_Limited)}
		c.retries += 1
		wait := e.retry_after >= 0 ? e.retry_after * 1000 : backoff_ms(c.retries)
		return {kind = .Wait, wait_ms = wait}
	}
	return done(.Refused)
}
