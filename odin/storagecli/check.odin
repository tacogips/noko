// Host side checks of worker replies and failure classification.
// See docs/migration/noko-storage-soko.md. Pure decisions over typed values. The reply
// frame was already decoded and bound to its attempt, generation, operation and target.
package storagecli

import storage "../storage"

// An etag is a bounded token of visible ASCII with no space. It reaches stdout verbatim.
etag_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > storage.ETAG_MAX {
		return false
	}
	for ch in transmute([]u8)s {
		if ch < 0x21 || ch > 0x7e {
			return false
		}
	}
	return true
}

// The continuation binding comes only from the checked grant and the request.
binding_for :: proc(gf: storage.Grant_Frame, req: storage.Request) -> storage.Binding {
	return storage.Binding {
		dir_dev = gf.dir_dev,
		dir_ino = gf.dir_ino,
		owner = gf.grant.owner,
		generation = gf.grant.generation,
		bucket = gf.grant.bucket,
		grant_pfx = gf.grant.prefix,
		list_prefix = req.name,
		limit = req.limit,
	}
}

// A page must continue from the request cursor, stay in the prefix, keep strict order and
// end in a token that binds to this identity and equals the final row.
list_ok :: proc(b: storage.Binding, cursor: string, entries: []storage.Entry, next: string) -> bool {
	marker := ""
	if len(cursor) != 0 {
		m, ok := storage.cursor_open(b, cursor)
		if !ok {
			return false
		}
		marker = m
	}
	last := ""
	if len(next) != 0 {
		m, ok := storage.cursor_open(b, next)
		if !ok {
			return false
		}
		last = m
	}
	for e in entries {
		if !etag_ok(e.etag) {
			return false
		}
	}
	return storage.page_ok(b.list_prefix, marker, b.limit, entries, last)
}

// Success must agree with what was asked. Nothing from the worker is trusted for size.
reply_ok :: proc(gf: storage.Grant_Frame, rf: storage.Request_Frame, rep: storage.Reply) -> bool {
	switch rf.req.verb {
	case .Put:
		return rep.size == u64(len(rf.payload)) && etag_ok(rep.etag)
	case .Get:
		return len(rep.data) <= storage.content_cap(gf.grant)
	case .Head:
		return etag_ok(rep.etag)
	case .List:
		return list_ok(binding_for(gf, rf.req), rf.cursor, rep.entries, rep.next)
	case .Delete:
		return true
	}
	return false
}

mutates :: proc(v: storage.Verb) -> bool {
	return v == .Put || v == .Delete
}

// A success counts only from a worker that was told to start: the whole start frame
// went out, as in the one start rule of odin/storage. written is what of it was
// accepted, clean and silent are the exit and stderr, matched is reply_ok.
success_ok :: proc(written, start_len: int, clean, silent, matched: bool) -> bool {
	return start_len > 0 && written == start_len && clean && silent && matched
}

// A loss the worker did not report. When the start frame may have reached a mutating
// worker, the outcome is unknown and the loss becomes the cause.
Failure :: struct {
	status: storage.Status,
	cause:  storage.Status,
}

lost :: proc(v: storage.Verb, started: bool, why: storage.Status) -> Failure {
	if started && mutates(v) {
		return Failure{.Unknown_Mutation, why}
	}
	return Failure{why, .Ok}
}

// The worker writes exactly one slug and a newline when it cannot reply. Anything else is
// not a slug. Only a known failure slug counts.
slug_status :: proc(text: []u8) -> (st: storage.Status, ok: bool) {
	if len(text) < 2 || text[len(text) - 1] != '\n' {
		return .Ok, false
	}
	body := string(text[:len(text) - 1])
	for s in storage.Status {
		if s != .Ok && body == storage.status_slug(s) {
			return s, true
		}
	}
	return .Ok, false
}
