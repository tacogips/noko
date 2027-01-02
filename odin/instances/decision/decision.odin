package instancedecision

// The pure state transition of one workflow instance key
// (docs/migration/noko-instances-graphql.md, "Admission and commit"). No
// storage, no IO and no allocation. The service derives every input from its
// locked snapshot and applies only the returned change. Replay drives the same
// procedures with model values.

// Revisions are positive signed 64-bit SQLite integers.
MAX_REVISION :: u64(max(i64))
// Live and deleted keys of one store share this capacity.
MAX_KEYS :: 4096

Scope :: enum u8 {
	User,
	Project,
}

// One key inside one store root.
Key :: struct {
	profile:  string,
	scope:    Scope,
	identity: string,
}

// Bytewise equality of all three parts. No scope or profile fallback.
same_key :: proc "contextless" (a, b: Key) -> bool {
	return a.profile == b.profile && a.scope == b.scope && a.identity == b.identity
}

Status :: enum u8 {
	Unused,
	Live,
	Deleted,
}

Verb :: enum u8 {
	Create,
	Show,
	Update,
	Remove,
}

Reason :: enum u8 {
	None,
	Already_Exists,
	Not_Found,
	Stale,
	Limit,
}

Effect :: enum u8 {
	None,
	Install,
	Rename,
	Tombstone,
}

// B is the immutable definition binding and N the display name.
Record :: struct($B, $N: typeid) {
	status:   Status,
	revision: u64,
	binding:  B,
	name:     N,
}

// Implicit selects exactly the prior revision the caller read under its writer
// lock. The zero value keeps every existing caller explicit.
Expectation :: enum u8 {
	Explicit,
	Implicit,
}

Request :: struct($B, $N: typeid) {
	verb:        Verb,
	expected:    u64,
	binding:     B, // Create, and Update when rebind is set. Already admitted.
	name:        N, // Create and Update
	expectation: Expectation,
	rebind:      bool, // Update replaces the binding
}

// Decide one request against the prior record. keys counts every used key of
// the store, deleted ones included. A refusal returns the prior record and no
// effect.
step :: proc(prior: Record($B, $N), req: Request(B, N), keys: int) -> (next: Record(B, N), reason: Reason, effect: Effect) {
	next = prior
	live := prior.status == .Live
	if req.verb == .Create {
		if live { return next, .Already_Exists, .None }
	} else if !live {
		return next, .Not_Found, .None
	}
	if req.verb == .Show { return next, .None, .None }
	expected := prior.revision if req.expectation == .Implicit else req.expected
	if expected != prior.revision { return next, .Stale, .None }
	if prior.revision >= MAX_REVISION || (prior.status == .Unused && keys >= MAX_KEYS) {
		return next, .Limit, .None
	}
	switch req.verb {
	case .Create:
		next = {status = .Live, revision = prior.revision + 1, binding = req.binding, name = req.name}
		return next, .None, .Install
	case .Update:
		next.revision = prior.revision + 1
		next.name = req.name
		if req.rebind { next.binding = req.binding }
		return next, .None, .Rename
	case .Remove:
		next = {}
		next.status = .Deleted
		next.revision = prior.revision + 1
		return next, .None, .Tombstone
	case .Show:
	}
	return prior, .Not_Found, .None
}
