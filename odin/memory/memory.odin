// Versioned durable memory, pure decision layer.
//
// The package has no files, SQLite, CLI or provider imports. It names the
// request, revision and outcome types and decides one append from three
// facts the store observed inside one write transaction: the stream head,
// the receipt of the delivery and the request itself. A pending decision is
// bound to the exact (scope, key) pair and parent until it is selected.
// Reopen discards pending work and never promotes it.
package memory

import "core:crypto/sha2"

MAX_VALUE :: 65536
MAX_NAME :: 128
// Versions fit a signed 64 bit column.
MAX_VERSION :: u64(max(i64))
DEFAULT_LIMIT :: 32
MAX_LIMIT :: 100

// Seeded defects for the negative controls. Empty in production, when none
// of the branches exist.
MUTANT :: #config(MEMORY_MUTANT, "")

Digest :: [32]u8

Verb :: enum u8 {
	Put,
	Update,
	Delete,
}

State :: enum u8 {
	Deleted,
	Live,
}

// One immutable committed revision. A deleted revision has a zero digest.
Revision :: struct {
	version: u64,
	parent:  u64,
	state:   State,
	digest:  Digest,
}

// A request borrows its strings. The digest covers the value for put and
// update and is zero for delete.
Request :: struct {
	scope:    string,
	key:      string,
	delivery: string,
	verb:     Verb,
	expected: u64,
	digest:   Digest,
}

// The greatest committed revision of the stream. exists is false when the
// stream has no row, which reads as version zero.
Head :: struct {
	exists:  bool,
	version: u64,
	state:   State,
}

// The row already holding the delivery, anywhere in the database.
Receipt :: struct {
	found:  bool,
	scope:  string,
	key:    string,
	verb:   Verb,
	rev:    Revision,
}

Outcome :: enum u8 {
	Append, // a new revision must be published
	Replay, // identical delivery, the original revision is the answer
	Conflict, // stale, wrong state or reused delivery, nothing changes
	Overflow, // the version space is exhausted, nothing changes
}

Decision :: struct {
	outcome: Outcome,
	rev:     Revision, // the revision to publish or the original on replay
}

// A decision staged but not yet selected by commit.
Pending :: struct {
	active: bool,
	scope:  string,
	key:    string,
	parent: u64,
	rev:    Revision,
}

head_version :: proc(h: Head) -> u64 {
	return h.version if h.exists else 0
}

@(private)
live_head :: proc(h: Head) -> bool {
	return h.exists && h.state == .Live
}

valid_name :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_NAME {
		return false
	}
	for c in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

digest_of :: proc(data: []u8) -> Digest {
	out: Digest
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}

HEX :: "0123456789abcdef"

// Lowercase hexadecimal of a digest, 64 bytes.
hex_of :: proc(d: Digest) -> [64]u8 {
	out: [64]u8
	digits: string = HEX
	for b, i in d {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
	return out
}

// Content equality across revision numbers: state and digest only.
same_content :: proc(a, b: Revision) -> bool {
	return a.state == b.state && a.digest == b.digest
}

// Replay needs the same pair, verb, parent and exact content.
@(private)
identical :: proc(r: Request, c: Receipt) -> bool {
	if !c.found || c.scope != r.scope || c.key != r.key || c.verb != r.verb || c.rev.parent != r.expected {
		return false
	}
	if r.verb == .Delete {
		return c.rev.state == .Deleted
	}
	return c.rev.state == .Live && c.rev.digest == r.digest
}

// Decide one request. Delivery resolves before freshness, so a retry after
// later commits replays and never conflicts with the advanced head.
decide :: proc(r: Request, h: Head, c: Receipt) -> Decision {
	when MUTANT == "append_retry" {
		// A retry appends again instead of replaying.
		if c.found && !identical(r, c) {
			return {.Conflict, {}}
		}
		if c.found {
			v := head_version(h)
			return {.Append, Revision{version = v + 1, parent = v, state = c.rev.state, digest = c.rev.digest}}
		}
	} else when MUTANT == "reuse_any_delivery" {
		// Any receipt with the same delivery replays, whatever it holds.
		if c.found {
			return {.Replay, c.rev}
		}
	} else {
		if c.found {
			if identical(r, c) {
				return {.Replay, c.rev}
			}
			return {.Conflict, {}}
		}
	}
	version := head_version(h)
	when MUTANT == "stale_accept" {
		// The expected parent is never compared.
	} else {
		if r.expected != version {
			return {.Conflict, {}}
		}
	}
	switch r.verb {
	case .Put:
		if live_head(h) {
			return {.Conflict, {}}
		}
	case .Update, .Delete:
		if !live_head(h) {
			return {.Conflict, {}}
		}
	}
	if version >= MAX_VERSION {
		return {.Overflow, {}}
	}
	rev := Revision {
		version = version + 1,
		parent  = version,
		state   = .Deleted if r.verb == .Delete else .Live,
		digest  = r.digest if r.verb != .Delete else Digest{},
	}
	when MUTANT == "tombstone_reset" {
		// Recreation after a tombstone restarts the stream.
		if r.verb == .Put && h.exists && h.state == .Deleted {
			rev.version = 1
			rev.parent = 0
		}
	}
	return {.Append, rev}
}

// Stage an append decision. Only an Append stages.
stage :: proc(r: Request, d: Decision) -> Pending {
	if d.outcome != .Append {
		return {}
	}
	return Pending{active = true, scope = r.scope, key = r.key, parent = d.rev.parent, rev = d.rev}
}

// Commit selects the staged revision only when the observed head is still the
// exact pair and parent it was bound to. A different pair never selects, even
// when both heads have the same version.
select :: proc(p: Pending, scope, key: string, h: Head) -> bool {
	when MUTANT == "select_early" {
		return p.active
	}
	if !p.active {
		return false
	}
	when MUTANT == "scope_leak" {
		return p.key == key && head_version(h) == p.parent
	} else {
		return p.scope == scope && p.key == key && head_version(h) == p.parent
	}
}

// Reopen after an interruption. Pending work is discarded, never promoted.
reopen :: proc(p: Pending) -> Pending {
	when MUTANT == "reopen_promote" {
		return p
	}
	return {}
}
