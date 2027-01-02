package specialist

// Pure decisions of the continuous `specialist serve`. No clock, no store and
// no allocation: the host passes both values in.
// See docs/migration/noko-specialist-serve.md.

SERVICE_TICK_MS :: 100      // the longest delay before a commit is noticed
SERVICE_RETRY_MS :: 30_000  // held jobs are tried again after this time

Service :: struct {
	started, passing, retrying: bool,
	settled:                    bool,
	change, settled_change:     i64,
	retry_ms, pass:             u64,
}

Service_Action :: enum {
	Wait,
	Begin,
	Continue,
}

// change is the store mark read before this step. A pass keeps the mark it began
// with, so a commit during the pass always causes another one.
service_step :: proc(s: ^Service, now_ms: u64, change: i64) -> Service_Action {
	if s.passing {return .Continue}
	retry := !s.started || (now_ms >= s.retry_ms && now_ms - s.retry_ms >= SERVICE_RETRY_MS)
	if !retry && change == s.change {return .Wait}
	if retry {s.retry_ms = now_ms}
	s.started, s.passing, s.retrying = true, true, retry
	s.change = change
	s.pass += 1
	return .Begin
}

service_pass_end :: proc(s: ^Service) {
	s.passing = false
}

// True once for each mark: cancels are settled also in the middle of a pass.
service_settle_due :: proc(s: ^Service, change: i64) -> bool {
	if s.settled && s.settled_change == change {return false}
	s.settled, s.settled_change = true, change
	return true
}

HELD_MAX :: 256

// key is a digest of the dispatch id, reason a hash of the reported text.
Held :: struct {
	key:          [32]u8,
	reason, pass: u64,
}

Holds :: struct {
	items: [HELD_MAX]Held,
	count: int,
}

Hold_Result :: enum {
	Full,
	Known,
	New,
}

@(private = "file")
held_find :: proc(h: ^Holds, key: [32]u8) -> ^Held {
	for &item in h.items[:h.count] {
		if item.key == key {return &item}
	}
	return nil
}

// A held job is marked as seen in this pass. It is skipped unless the pass is a
// retry.
holds_skip :: proc(h: ^Holds, key: [32]u8, pass: u64, retrying: bool) -> bool {
	item := held_find(h, key)
	if item == nil {return false}
	item.pass = pass
	return !retrying
}

// .New means that the reason has not been reported for this job. A full table
// stays unchanged.
holds_put :: proc(h: ^Holds, key: [32]u8, reason, pass: u64) -> Hold_Result {
	item := held_find(h, key)
	if item != nil {
		same := item.reason == reason
		item.reason, item.pass = reason, pass
		return .Known if same else .New
	}
	if h.count >= HELD_MAX {return .Full}
	h.items[h.count] = Held{key, reason, pass}
	h.count += 1
	return .New
}

// Drops the jobs that this pass did not see: they ran or are no longer queued.
holds_sweep :: proc(h: ^Holds, pass: u64) {
	kept := 0
	for i in 0 ..< h.count {
		if h.items[i].pass != pass {continue}
		h.items[kept] = h.items[i]
		kept += 1
	}
	h.count = kept
}
