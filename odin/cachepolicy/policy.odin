// Pure cache decisions. The durable store and the Quint replay both call these
// procedures, so a changed comparison is visible to both. No files, clock,
// environment or native code.
package cachepolicy

import "core:crypto/sha2"
import "core:strings"
import "core:unicode/utf8"

MAXIMUM_FRAME_BYTES :: 67_108_864
ROW_OVERHEAD :: 512
MAX_BATCH :: 1024
MAX_REFERENCES :: 10_000
MAX_NODES :: 1_000_000
MAX_REFERENCE_DEPTH :: 64
MAX_TTL_SECONDS :: 31_536_000
MAX_CAPACITY :: 68_719_476_736
DEFAULT_TTL_SECONDS :: 86_400
DEFAULT_CAPACITY :: 268_435_456
EXCHANGE_PREFIX :: "00000000000000000000000000000000"

// Targeted defects for replay only. Production builds leave this empty.
CACHE_MUTANT :: #config(CACHE_MUTANT, "")

Policy :: struct {
	ttl_seconds: i64,
	max_bytes:   i64,
}

DEFAULT_POLICY :: Policy{DEFAULT_TTL_SECONDS, DEFAULT_CAPACITY}

policy_valid :: proc(p: Policy) -> bool {
	return p.ttl_seconds >= 1 && p.ttl_seconds <= MAX_TTL_SECONDS && p.max_bytes >= 1 && p.max_bytes <= MAX_CAPACITY
}

// Rows with fetched_ms at or below the cutoff are expired. now_ms is
// nonnegative and ttl is bounded, so the subtraction cannot overflow.
expiry_cutoff :: proc(now_ms, ttl_seconds: i64) -> i64 {
	cutoff := now_ms - ttl_seconds * 1000
	when CACHE_MUTANT == "expiry_equality" {
		cutoff -= 1
	}
	return cutoff
}

expired :: proc(fetched_ms, now_ms, ttl_seconds: i64) -> bool {
	return fetched_ms <= expiry_cutoff(now_ms, ttl_seconds)
}

// A put time must be nonnegative, not in the future, still live and have an
// expiry that can be written.
fetched_admissible :: proc(fetched_ms, now_ms, ttl_seconds: i64) -> bool {
	_, writable := expiry_ms(fetched_ms, ttl_seconds)
	return writable && fetched_ms <= now_ms && !expired(fetched_ms, now_ms, ttl_seconds)
}

// Equal times may replace. A strictly newer stored row wins.
replaces :: proc(stored_fetched_ms, new_fetched_ms: i64) -> bool {
	return new_fetched_ms >= stored_fetched_ms
}

Row_Rank :: struct {
	seq:       i64,
	scope:     string,
	key:       string,
	bytes:     i64,
	protected: bool,
}

Eviction :: enum u8 {
	Within, // total is at or below capacity
	Evict,
	Protected_Full,
}

rank_less :: proc(a, b: Row_Rank) -> bool {
	if a.seq != b.seq {
		return a.seq < b.seq
	}
	when CACHE_MUTANT == "reversed_ties" {
		if a.scope != b.scope {
			return a.scope > b.scope
		}
		return a.key > b.key
	} else {
		if a.scope != b.scope {
			return a.scope < b.scope
		}
		return a.key < b.key
	}
}

// Evict only while total strictly exceeds capacity. The victim is the least
// unprotected (sequence, scope, key) tuple in binary order.
next_victim :: proc(rows: []Row_Rank, total, capacity: i64) -> (index: int, decision: Eviction) {
	if total <= capacity {
		return -1, .Within
	}
	index = -1
	for row, i in rows {
		when CACHE_MUTANT != "ignore_protection" {
			if row.protected {
				continue
			}
		}
		if index < 0 || rank_less(row, rows[index]) {
			index = i
		}
	}
	if index < 0 {
		return -1, .Protected_Full
	}
	return index, .Evict
}

Check :: enum u8 {
	Apply,
	Skip,
	Conflict,
}

// Protect requires a live row. Delete treats a missing row as a no-op.
check_revision :: proc(exists: bool, current, expected: string, missing_is_noop: bool) -> Check {
	if !exists {
		return .Skip if missing_is_noop else .Conflict
	}
	when CACHE_MUTANT != "accept_stale" {
		if current != expected {
			return .Conflict
		}
	}
	return .Apply
}

// No expected revision requires live absence.
check_exchange :: proc(live: bool, current: string, has_expected: bool, expected: string) -> bool {
	if live != has_expected {
		return false
	}
	when CACHE_MUTANT == "accept_stale" {
		return true
	} else {
		return !live || current == expected
	}
}

// Protected bytes outside the batch plus the whole batch must fit.
protected_fits :: proc(protected_total, protected_batch, batch_total, capacity: i64) -> bool {
	return protected_total - protected_batch + batch_total <= capacity
}

// The single publication decision. Only a clean operation may commit.
commit_allowed :: proc(failed: bool) -> bool {
	when CACHE_MUTANT == "partial_commit" {
		return true
	} else {
		return !failed
	}
}

// ASCII id of 1 to 128 bytes. Reserved prefixes serve existing-only calls.
valid_id :: proc(id: string, maintenance: bool) -> bool {
	if len(id) < 1 || len(id) > 128 {
		return false
	}
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {
			return false
		}
	}
	return maintenance || !reserved_name(id)
}

reserved_name :: proc(s: string) -> bool {
	return strings.has_prefix(s, "x-gateway-") || strings.has_prefix(s, "x-plugin-")
}

@(private)
edge_space :: proc(r: rune) -> bool {
	switch r {
	case 0x09 ..= 0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000 ..= 0x200b, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
		return true
	}
	return false
}

// Nonempty UTF-8 within max bytes, without NUL or edge whitespace.
valid_name :: proc(s: string, max_len: int) -> bool {
	if len(s) < 1 || len(s) > max_len || !utf8.valid_string(s) || strings.index_byte(s, 0) >= 0 {
		return false
	}
	first, _ := utf8.decode_rune_in_string(s)
	last, _ := utf8.decode_last_rune_in_string(s)
	return !edge_space(first) && !edge_space(last)
}

valid_revision :: proc(s: string) -> bool {
	if len(s) != 64 {
		return false
	}
	for i in 0 ..< 64 {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

Revision :: [64]u8

@(private)
hex_digit :: proc(n: u8) -> u8 {
	return '0' + n if n < 10 else 'a' + n - 10
}

// SHA-256 over scope, NUL and the canonical document. The exchange namespace
// is reserved, so a matching digest has its first digit replaced.
content_revision :: proc(scope, document: string) -> (out: Revision) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)scope)
	zero := [1]u8{0}
	sha2.update(&ctx, zero[:])
	sha2.update(&ctx, transmute([]u8)document)
	digest: [32]u8
	sha2.final(&ctx, digest[:])
	for b, i in digest {
		out[2 * i] = hex_digit(b >> 4)
		out[2 * i + 1] = hex_digit(b & 15)
	}
	if string(out[:32]) == EXCHANGE_PREFIX {
		out[0] = '1'
	}
	return
}

// The revision of an ordinary put: the scope and the canonical document of key,
// normalized time and canonical payload. Recency, protection and the durable
// sequence are no part of it, so putting the same content again keeps it. write
// is the sequence the row takes; only the replay mutant reads it.
put_revision :: proc(scope, key: string, fetched_ms: i64, payload: string, write: i64) -> Revision {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	// A timestamp has no character that JSON escapes.
	strings.write_string(&b, `{"fetchedAt":"`)
	write_ms(&b, fetched_ms)
	strings.write_string(&b, `","key":`)
	write_string(&b, key)
	strings.write_string(&b, `,"payload":`)
	strings.write_string(&b, payload)
	strings.write_byte(&b, '}')
	// The first write stays right, so a replay diverges on the repeated put and
	// its trace can be shrunk.
	when CACHE_MUTANT == "fresh_revision" {
		if write > 1 {
			write_int(&b, write)
		}
	}
	return content_revision(scope, strings.to_string(b))
}

// 32 zero digits, 16 hex digits of the durable sequence and 16 zero digits.
exchange_revision :: proc(sequence: i64) -> (out: Revision) {
	for i in 0 ..< 64 {
		out[i] = '0'
	}
	v := u64(sequence)
	for i := 47; i >= 32; i -= 1 {
		out[i] = hex_digit(u8(v & 15))
		v >>= 4
	}
	return
}

// The sequence named by a revision of the exchange namespace. named is false
// for a content revision and for a spelling exchange_revision never writes.
exchange_sequence :: proc(revision: string) -> (sequence: u64, named: bool) {
	if !valid_revision(revision) || revision[:32] != EXCHANGE_PREFIX || revision[48:] != EXCHANGE_PREFIX[:16] {
		return 0, false
	}
	for i in 32 ..< 48 {
		c := revision[i]
		sequence = sequence << 4 | u64(c - '0' if c <= '9' else c - 'a' + 10)
	}
	return sequence, true
}

// A rank is never negative, which would sort ahead of every real victim. The
// durable counter is at or above everything a row shows it has issued, so the
// next sequence repeats neither a rank nor an exchange revision.
counter_covers :: proc(counter, rank: i64, revision: string) -> bool {
	if rank < 0 || rank > counter {
		return false
	}
	issued, named := exchange_sequence(revision)
	return !named || issued <= u64(counter)
}
