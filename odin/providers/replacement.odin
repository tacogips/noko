package providers

// Local authority for one registration in the caller's private namespace.
Replacement_Grant :: struct {
	namespace: string,
	id:        string,
	rights:    Grant,
}

// A whole-row request, separate from the shared operation and wire types.
// Text and custom declarations are borrowed for the call.
Replacement :: struct {
	grant:    Replacement_Grant,
	expected: u64,
	id:       string,
	driver:   Driver,
	env:      string, // empty means absent
	custom:   []string,
}

replacement_authorized :: proc(namespace: string, request: ^Replacement) -> bool {
	return namespace == request.grant.namespace && request.id == request.grant.id &&
	       .Add in request.grant.rights && .Remove in request.grant.rights
}

// Check the target at the supplied head, including the implicit empty profile.
replacement_target :: proc(cur: ^Snapshot, namespace: string, request: ^Replacement) -> (int, Reason) {
	if !replacement_authorized(namespace, request) {return -1, .Forbidden}
	if r := check_write_revision(cur, request.expected); r != .None {return -1, r}
	if r := check_registration_id(request.id); r != .None {return -1, r}
	index := find_registration(cur, request.id)
	if index < 0 {return -1, .Missing}
	return index, .None
}

// cur and next must not alias. Rejections leave next equal to cur.
decide_replacement :: proc(cur: ^Snapshot, namespace: string, request: ^Replacement, next: ^Snapshot) -> Reason {
	next^ = cur^
	index, reason := replacement_target(cur, namespace, request)
	if reason != .None {return reason}
	if _, ok := descriptor(request.driver); !ok {return .Bad_Value}
	if len(request.custom) > MAX_CUSTOM {return .Bad_Value}

	reg := Registration{driver = request.driver}
	reg.id, _ = text_make(request.id)
	if request.env != "" {
		if r := check_registration_env(request.driver, request.env); r != .None {return r}
		reg.env, _ = text_make(request.env)
	}
	for model in request.custom {
		if !models_add(&reg.custom, model) {return .Bad_Value}
	}
	next.regs[index] = reg
	if reg != cur.regs[index] {drop_observation(next, request.id)}
	next.revision = cur.revision + 1
	return .None
}
