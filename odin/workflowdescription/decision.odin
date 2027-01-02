package workflowdescription

// The read decision. proofs/WorkflowDescription.lean proves these comparisons.

Facts :: struct {
	read, source, found, same_authority, same_id, current, active: bool,
	scope: Scope,
	verb: Verb,
}

Access :: enum u8 {Allow, Unauthorized, Hidden, Inactive}

// Rights and scope precede existence. Only an authorized reader of a visible
// current head can learn that it is inactive. Only status reads it then.
decide :: proc(f: Facts) -> Access {
	if !f.read || !f.source {return .Unauthorized}
	// An unscoped mutable user row is neither a user nor a project package.
	if f.scope != .Auto {return .Hidden}
	if !f.found || !f.same_authority || !f.same_id || !f.current {return .Hidden}
	if f.verb != .Status && !f.active {return .Inactive}
	return .Allow
}
