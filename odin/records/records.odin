// Private workflow records, pure layer.
//
// The package has no files, SQLite, process, CLI or provider imports. It
// names the admission rules for scopes and keys, decides one checked
// transition per stream with the R5 memory decision, and holds an in-memory
// reference store that the tests drive. The owner process that persists the
// same transitions is a separate package and is not part of this layer.
package records

import memory "../memory"

MAX_SCOPE :: 512
MAX_KEY :: 1024
MAX_JSON :: 1000000
MAX_OUTPUT :: 4000000
MAX_DEPTH :: 64
DEFAULT_LIMIT :: 100
MAX_LIMIT :: 100
MAX_OFFSET :: 100000

PAGE_STATE_PREFIX :: "noko/page-state/"
GATEWAY_PREFIX :: "noko/gateway/"

// Seeded defects for the negative controls. Empty in production.
MUTANT :: #config(RECORDS_MUTANT, "")

Error :: enum u8 {
	None,
	Bad_Scope,
	Bad_Key,
	Reserved_Key,
	Conflict,
	Overflow,
	Too_Large,
	Bad_Page,
}

// A stream is identified by scope, kind and exact key bytes. Internal
// kinds never meet ordinary calls, even for an empty prefix.
Kind :: enum u8 {
	Ordinary,
	Internal,
}

Head :: struct {
	exists:   bool,
	live:     bool,
	revision: u64,
}

Op :: enum u8 {
	Set,
	Delete,
}

Verdict :: enum u8 {
	Applied, // the revision advanced by exactly one
	Noop, // a matching delete of a missing or deleted head, no advance
	Conflict, // the expectation does not match, nothing changes
	Overflow, // the revision space is exhausted, nothing changes
}

Decision :: struct {
	verdict:  Verdict,
	revision: u64, // the head revision after the call
	created:  bool, // Put on absence or deletion, Update on a live head
}

blank :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if !(c == ' ' || c == '\t' || c == '\n' || c == '\r') {
			return false
		}
	}
	return true
}

valid_scope :: proc(scope: string) -> bool {
	return len(scope) >= 1 && len(scope) <= MAX_SCOPE
}

has_prefix :: proc(s, p: string) -> bool {
	return len(s) >= len(p) && s[:len(p)] == p
}

reserved :: proc(key: string) -> bool {
	return has_prefix(key, PAGE_STATE_PREFIX) || has_prefix(key, GATEWAY_PREFIX)
}

// Admit a key for an ordinary call. Bytes are compared as given, never
// decoded or normalized. Embedded NUL is an ordinary byte.
admit_key :: proc(key: string) -> Error {
	if blank(key) || len(key) > MAX_KEY {
		return .Bad_Key
	}
	if reserved(key) {
		return .Reserved_Key
	}
	return .None
}

// Admit a key for the internal page-state kind. Only the reserved page
// prefix is accepted there.
admit_page_key :: proc(key: string) -> Error {
	if len(key) > MAX_KEY || !has_prefix(key, PAGE_STATE_PREFIX) || len(key) == len(PAGE_STATE_PREFIX) {
		return .Bad_Key
	}
	return .None
}

admit_page :: proc(limit, offset: int) -> (lim: int, off: int, err: Error) {
	lim = limit if limit != 0 else DEFAULT_LIMIT
	if lim < 1 || lim > MAX_LIMIT || offset < 0 || offset > MAX_OFFSET {
		return 0, 0, .Bad_Page
	}
	return lim, offset, .None
}

// Decide one call from the full stream head and the pinned expectation.
// Uses the R5 memory decision with an empty receipt for the append rules.
decide :: proc(op: Op, h: Head, expected: u64, digest: memory.Digest) -> Decision {
	if op == .Delete && h.revision == expected && !h.live {
		return {.Noop, h.revision, false}
	}
	verb := memory.Verb.Delete
	if op == .Set {
		verb = .Update if h.live else .Put
	}
	req := memory.Request{verb = verb, expected = expected, digest = digest}
	mh := memory.Head{exists = h.exists, version = h.revision, state = .Live if h.live else .Deleted}
	d := memory.decide(req, mh, {})
	switch d.outcome {
	case .Append:
		return {.Applied, d.rev.version, verb == .Put}
	case .Overflow:
		return {.Overflow, h.revision, false}
	case .Replay, .Conflict:
	}
	return {.Conflict, h.revision, false}
}
