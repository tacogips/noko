// Scope bound snapshots, pure decision layer.
//
// Same rules as memory.odin. No files, SQLite, CLI or provider imports. The
// store observes the epoch, the receipt of the delivery and the heads inside
// one write transaction. These procedures decide admission, lifetime, the
// restore projection and the manifest commitment from those facts only.
package memory

import "core:crypto/sha2"

MAX_ENTRIES :: 1024
MAX_MAP_BYTES :: 16 * 1024 * 1024
MAX_ACTIVE :: 64
MAX_PIN_BYTES :: 64 * 1024 * 1024
MAX_SNAP_RECEIPTS :: 4096
MAX_TTL :: 2592000
// Epochs fit a signed 64 bit column.
MAX_EPOCH :: u64(max(i64))

MANIFEST_TAG :: "noko.memory.snapshot.v1"

Snap_Verb :: enum u8 {
	Capture,
	Restore,
}

// A request borrows its strings. expires is zero for restore.
Snap_Request :: struct {
	verb:     Snap_Verb,
	id:       string,
	expected: u64,
	expires:  u64,
}

// The snapshot receipt of the delivery inside the requested scope.
Snap_Receipt :: struct {
	found:    bool,
	verb:     Snap_Verb,
	id:       string,
	expected: u64,
	expires:  u64,
}

Snap_Outcome :: enum u8 {
	Apply, // a fresh operation may publish
	Replay, // identical delivery, the stored acknowledgement is the answer
	Conflict, // stale epoch, reused ID or changed tuple, nothing changes
	Overflow, // the epoch space is exhausted, nothing changes
}

// One head of a scope at a cut. The key is copied so entries own their bytes.
Entry :: struct {
	key_buf: [MAX_NAME]u8,
	key_len: u8,
	version: u64,
	state:   State,
	digest:  Digest,
}

make_entry :: proc(key: string, rev: Revision) -> (e: Entry, ok: bool) {
	if !valid_name(key) {
		return {}, false
	}
	copy(e.key_buf[:], key)
	e.key_len = u8(len(key))
	e.version = rev.version
	e.state = rev.state
	e.digest = rev.digest
	return e, true
}

// Borrowed from the entry, valid while the entry lives.
entry_key :: proc(e: ^Entry) -> string {
	return string(e.key_buf[:e.key_len])
}

// One append of a restore. expected is the current head version of the key.
Step :: struct {
	entry:    Entry, // key and target digest, version holds the expected parent
	verb:     Verb,
}

// The next epoch of an invalidating commit. Never reaches the signed maximum.
next_epoch :: proc(e: u64) -> (u64, bool) {
	if e >= MAX_EPOCH {
		return e, false
	}
	when MUTANT == "epoch_rewind" {
		return 0, true
	}
	return e + 1, true
}

// A pin is usable strictly before its expiry.
active :: proc(now, expires: u64) -> bool {
	when MUTANT == "inclusive_expiry" {
		return now <= expires
	}
	return now < expires
}

// A capture lifetime is above now and at most thirty days ahead.
valid_expiry :: proc(now, expires: u64) -> bool {
	if now > MAX_EPOCH - MAX_TTL {
		return false
	}
	return now < expires && expires <= now + MAX_TTL
}

@(private)
same_tuple :: proc(r: Snap_Request, c: Snap_Receipt) -> bool {
	if !c.found || c.verb != r.verb || c.id != r.id || c.expected != r.expected {
		return false
	}
	return r.verb == .Restore || c.expires == r.expires
}

// Decide one snapshot operation. The delivery resolves before freshness so a
// retry after later writes or expiry replays and never conflicts.
decide_snapshot :: proc(r: Snap_Request, epoch: u64, c: Snap_Receipt, id_used: bool) -> Snap_Outcome {
	if c.found {
		if same_tuple(r, c) {
			return .Replay
		}
		return .Conflict
	}
	when MUTANT == "stale_epoch_accept" {
		// The expected epoch is never compared.
	} else {
		if r.expected != epoch {
			return .Conflict
		}
	}
	if r.verb == .Capture {
		if id_used {
			return .Conflict
		}
		return .Apply
	}
	if epoch >= MAX_EPOCH {
		return .Overflow
	}
	return .Apply
}

@(private)
compare_keys :: proc(a, b: string) -> int {
	n := min(len(a), len(b))
	for i in 0 ..< n {
		if a[i] != b[i] {
			return -1 if a[i] < b[i] else 1
		}
	}
	if len(a) == len(b) {
		return 0
	}
	return -1 if len(a) < len(b) else 1
}

// True when the keys are strictly ascending in binary order.
sorted_entries :: proc(entries: []Entry) -> bool {
	for i in 1 ..< len(entries) {
		if compare_keys(entry_key(&entries[i - 1]), entry_key(&entries[i])) >= 0 {
			return false
		}
	}
	return true
}

// Number of distinct keys across two sorted maps.
union_size :: proc(a, b: []Entry) -> int {
	i, j, n := 0, 0, 0
	for i < len(a) || j < len(b) {
		order := 0
		if i >= len(a) {
			order = 1
		} else if j >= len(b) {
			order = -1
		} else {
			order = compare_keys(entry_key(&a[i]), entry_key(&b[j]))
		}
		if order <= 0 {
			i += 1
		}
		if order >= 0 {
			j += 1
		}
		n += 1
	}
	return n
}

// Project the captured live bytes onto the current heads. Both inputs are
// sorted by key. Absence and deletion both target non-live. Equal states and
// bytes are skipped. out needs room for len(captured) + len(current) steps.
plan_restore :: proc(captured, current: []Entry, out: []Step) -> (n: int, ok: bool) {
	if !sorted_entries(captured) || !sorted_entries(current) || len(out) < len(captured) + len(current) {
		return 0, false
	}
	i, j := 0, 0
	for i < len(captured) || j < len(current) {
		order := 0
		if i >= len(captured) {
			order = 1
		} else if j >= len(current) {
			order = -1
		} else {
			order = compare_keys(entry_key(&captured[i]), entry_key(&current[j]))
		}
		target: Entry
		have: Entry
		has_target, has_cur := false, false
		if order <= 0 {
			target = captured[i]
			has_target = true
			i += 1
		}
		if order >= 0 {
			have = current[j]
			has_cur = true
			j += 1
		}
		target_live := has_target && target.state == .Live
		cur_live := has_cur && have.state == .Live
		step: Step
		switch {
		case target_live && cur_live:
			if target.digest == have.digest {
				continue
			}
			step = Step{entry = target, verb = .Update}
			step.entry.version = have.version
		case target_live:
			step = Step{entry = target, verb = .Put}
			step.entry.version = have.version if has_cur else 0
		case cur_live:
			when MUTANT == "omit_delete" {
				continue
			}
			step = Step{entry = have, verb = .Delete}
			step.entry.digest = {}
		case:
			continue
		}
		out[n] = step
		n += 1
	}
	return n, true
}

@(private)
absorb_u64 :: proc(ctx: ^sha2.Context_256, v: u64) {
	b: [8]u8
	for i in 0 ..< 8 {
		b[i] = u8(v >> u64(56 - 8 * i))
	}
	sha2.update(ctx, b[:])
}

@(private)
absorb_bytes :: proc(ctx: ^sha2.Context_256, s: string) {
	absorb_u64(ctx, u64(len(s)))
	sha2.update(ctx, transmute([]u8)s)
}

// The commitment to scope, ID, cut, expiry, count and every projected field.
manifest_digest :: proc(scope, id: string, epoch, expires: u64, entries: []Entry) -> Digest {
	out: Digest
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	absorb_bytes(&ctx, MANIFEST_TAG)
	absorb_bytes(&ctx, scope)
	absorb_bytes(&ctx, id)
	absorb_u64(&ctx, epoch)
	absorb_u64(&ctx, expires)
	absorb_u64(&ctx, u64(len(entries)))
	for i in 0 ..< len(entries) {
		e := entries[i]
		absorb_bytes(&ctx, entry_key(&e))
		absorb_u64(&ctx, e.version)
		absorb_u64(&ctx, u64(e.state))
		d := e.digest
		sha2.update(&ctx, d[:])
	}
	sha2.final(&ctx, out[:])
	return out
}

// The internal delivery of one restore child, `.r<R>.<N>` in ASCII. buf holds
// at most 44 bytes. The leading dot lies outside valid_name.
child_delivery :: proc(buf: ^[44]u8, record, index: u64) -> string {
	n := 0
	buf[n] = '.'
	n += 1
	buf[n] = 'r'
	n += 1
	n += put_decimal(buf[n:], record)
	buf[n] = '.'
	n += 1
	n += put_decimal(buf[n:], index)
	return string(buf[:n])
}

@(private)
put_decimal :: proc(dst: []u8, v: u64) -> int {
	tmp: [20]u8
	i := len(tmp)
	x := v
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	return copy(dst, tmp[i:])
}

// Parse a canonical child delivery back to its record and index.
parse_child_delivery :: proc(s: string) -> (record, index: u64, ok: bool) {
	if len(s) < 5 || len(s) > 44 || s[0] != '.' || s[1] != 'r' {
		return 0, 0, false
	}
	dot := -1
	for i in 2 ..< len(s) {
		if s[i] == '.' {
			dot = i
			break
		}
	}
	if dot < 3 || dot == len(s) - 1 {
		return 0, 0, false
	}
	record, ok = canonical_u64(s[2:dot])
	if !ok || record < 1 {
		return 0, 0, false
	}
	index, ok = canonical_u64(s[dot + 1:])
	return record, index, ok
}

@(private)
canonical_u64 :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) < 1 || len(s) > 20 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, true
}
