package webdevice

// The bounded in-memory state machine over the same decisions as the durable
// store. The model replay and the native tests drive it. Every operation first
// passes the clock guard and only then reads or changes a device.

Entry :: struct {
	used:     bool,
	id:       [TOKEN_LEN]u8,
	code:     [CODE_LEN]u8,
	record:   Record,
	user:     [USER_MAX]u8,
	user_len: int,
}

Table :: struct {
	policy:      Policy,
	last_now:    i64,
	entries:     [TABLE_SLOTS]Entry,
	starts:      [RATE_SLOTS]i64,
	start_count: int,
}

table_init :: proc(t: ^Table, policy := DEFAULT_POLICY) -> bool {
	t^ = {}
	if !policy_valid(policy) {return false}
	t.policy = policy
	return true
}

@(private)
observe :: proc(t: ^Table, now: i64) -> bool {
	if !policy_valid(t.policy) || !clock_ok(t.last_now, now) {return false}
	t.last_now = now
	return true
}

find :: proc(t: ^Table, id: string) -> (^Entry, bool) {
	if !valid_token(id) {return nil, false}
	for &e in t.entries {
		if e.used && string(e.id[:]) == id {return &e, true}
	}
	return nil, false
}

entry_user :: proc(e: ^Entry) -> string {
	return string(e.user[:e.user_len])
}

active_count :: proc(t: ^Table, now: i64) -> (count: int) {
	for &e in t.entries {
		if e.used && occupies(e.record, now) {count += 1}
	}
	return
}

// The caller supplies fresh random id, secret and code.
start :: proc(t: ^Table, id, secret, code: string, now: i64) -> Error {
	if !observe(t, now) {return .Store_Unavailable}
	if !valid_token(id) || !valid_token(secret) || len(code) != CODE_LEN {return .Store_Unavailable}
	for &e in t.entries {
		if e.used && open_status(e.record.status) && !live(e.record.expires_at, now) {e = {}}
	}
	kept := 0
	for i in 0 ..< t.start_count {
		if in_window(t.policy, t.starts[i], now) {
			t.starts[kept] = t.starts[i]
			kept += 1
		}
	}
	t.start_count = kept
	decided := decide_start(t.policy, active_count(t, now), t.start_count, now)
	if decided != .None {return decided}
	if _, taken := find(t, id); taken {return .Store_Unavailable}
	// Prefer a never used slot so finished devices stay visible while space lasts.
	slot: ^Entry
	for &e in t.entries {
		if !e.used {
			slot = &e
			break
		}
		if slot == nil && !open_status(e.record.status) {slot = &e}
	}
	if slot == nil {return .Capacity}
	slot^ = {used = true, record = {status = .Pending, digest = hash_secret(secret), expires_at = now + t.policy.ttl_seconds}}
	copy(slot.id[:], id)
	copy(slot.code[:], code)
	t.starts[t.start_count] = now
	t.start_count += 1
	return .None
}

info :: proc(t: ^Table, id: string, now: i64) -> (code: [CODE_LEN]u8, err: Error) {
	if !observe(t, now) {return {}, .Store_Unavailable}
	e, found := find(t, id)
	if !found {return {}, .Expired}
	if refused := decide_info(e.record, now); refused != .None {return {}, refused}
	return e.code, .None
}

// The narrow approval seam of a later login ceremony.
approve :: proc(t: ^Table, id, user: string, now: i64) -> Error {
	if !observe(t, now) {return .Store_Unavailable}
	e, found := find(t, id)
	if !found {return .Expired}
	if err := decide_approve(e.record, user, now); err != .None {return err}
	e.record.status = .Authorized
	e.user_len = copy(e.user[:], user)
	return .None
}

revoke :: proc(t: ^Table, id: string, now: i64) -> Error {
	if !observe(t, now) {return .Store_Unavailable}
	e, found := find(t, id)
	if !found {return .Expired}
	if err := decide_revoke(e.record, now); err != .None {return err}
	e.record.revoked = true
	return .None
}

// The returned user borrows the table and is set only for an authorized poll.
poll :: proc(t: ^Table, id, secret: string, now: i64) -> (state: Poll_State, user: string, err: Error) {
	if !observe(t, now) {return .Pending, "", .Store_Unavailable}
	e, found := find(t, id)
	if !found {return .Pending, "", .Expired}
	next: Status
	next, state, err = decide_poll(e.record, secret, now)
	e.record.status = next
	if state == .Authorized {user = entry_user(e)}
	return
}

cancel :: proc(t: ^Table, id, secret: string, now: i64) -> Error {
	if !observe(t, now) {return .Store_Unavailable}
	e, found := find(t, id)
	if !found {return .Expired}
	next, err := decide_cancel(e.record, secret, now)
	e.record.status = next
	return err
}
