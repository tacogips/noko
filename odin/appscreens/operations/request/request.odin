// Exact request and cursor comparisons for the local Operations action.
package operations_request

import x "../../../instanceexecution"

Intent :: enum u8 {
	Preview,
	Confirm,
	Lookup,
}

Decision :: enum u8 {
	Stale,
	Preview,
	Lookup,
	Admit,
}

matches :: proc "contextless" (a, b: x.Record) -> bool {
	return a.session != 0 && a.session == b.session && a.revision == b.revision && a.selected == b.selected
}

// The caller must check profile, root, scope, live binding and workflow before
// asking. A missing historical record can never turn a lookup into admission.
classify :: proc "contextless" (
	intent: Intent, consent: bool, proposed, existing: x.Record, retired: bool, fresh: x.Decision,
) -> Decision {
	if existing.session != 0 {
		if intent != .Preview && !retired && matches(proposed, existing) {return .Lookup}
		return .Stale
	}
	if fresh.reason != .None || fresh.effect != .Reserve || !matches(proposed, fresh.record) ||
	   proposed.session >= x.MAX_SESSION {return .Stale}
	switch intent {
	case .Preview: return .Preview
	case .Confirm: return .Admit if consent else .Stale
	case .Lookup:  return .Stale
	}
	return .Stale
}

Cursor :: struct {
	session, head, after: u64,
	chain: [32]u8,
}

page_matches :: proc "contextless" (cursor, head: Cursor) -> bool {
	return cursor.session != 0 && cursor.session == head.session && cursor.head != 0 &&
		cursor.head == head.head && cursor.chain == head.chain && cursor.after <= head.head
}
