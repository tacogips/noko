#+build darwin
package instances

import "core:mem"
import d "decision"
import fp "../flowplan"

// Admit the operator's definition: compute and assistant agent steps, no
// dependencies and no reviewer, whose workflow id is exactly the requested one.
@(private)
admit_definition :: proc(path, workflow: string, allocator: mem.Allocator) -> (binding: Binding, why: Error) {
	source := read_definition(path, allocator) or_return
	defer delete(source, allocator)
	return admit_source_bytes(source, workflow, allocator)
}

@(private)
admit_source_bytes :: proc(source: []u8, workflow: string, allocator: mem.Allocator) -> (binding: Binding, why: Error) {
	plan, diagnostic := fp.compile(source, nil, allocator)
	defer fp.release(&plan)
	if plan == nil || diagnostic.code != .None {
		return {}, .Resource if diagnostic.code == .Out_Of_Memory else .Invalid_Definition
	}
	if fp.admit(&plan, {roles = {.Compute, .Assistant}, agent = true}).code != .None { return {}, .Definition_Denied }
	summary, ok := fp.summary(&plan)
	if !ok { return {}, .Invalid_Definition }
	if summary.id != workflow { return {}, .Workflow_Mismatch }
	// The summary borrows the plan, so copy before release.
	binding.workflow, ok = text_make(summary.id)
	if !ok { return {}, .Invalid_Definition }
	binding.revision, binding.instance = summary.revision, summary.instance
	return binding, .None
}

// The same admission for source bytes the caller already holds under its own
// authority, such as one pinned catalog snapshot.
admit_source :: proc(source: []u8, workflow: string, allocator := context.allocator) -> (Binding, Error) {
	return admit_source_bytes(source, workflow, allocator)
}

// The device and inode of one private store root.
root_identity :: proc(root: string) -> (Root_Pin, Error) {
	dir, _, why := open_root(root)
	if why != .None { return {}, why }
	defer _ = close_fd(dir)
	meta, ok := fd_meta(dir)
	if !ok { return {}, .IO }
	return {meta.device, meta.inode}, .None
}

// Room for one document, its patch and their parsed forms. Wiped on release.
@(private)
CONFIGURATION_ARENA :: 1024 * 1024

// Fill the public key names of one stored document.
@(private)
item_keys :: proc(keys: ^Item_Keys, document: string, arena: mem.Allocator) -> Error {
	object, ok := decode_document(document, arena)
	if !ok || !configuration_keys(object, DEFAULT_VARIABLES, &keys.defaults, arena) ||
	   !configuration_keys(object, NODE_PATCHES, &keys.patches, arena) {
		return .Corrupt
	}
	return .None
}

// Keys of every listed or shown item of a version with documents.
@(private)
read_keys :: proc(db: rawptr, r: ^Result, scratch: ^mem.Arena) -> Error {
	if len(r.items) == 0 { return .None }
	keys, err := make([]Item_Keys, len(r.items), r.allocator)
	if err != nil { return .Resource }
	r.keys = keys
	for &item, i in r.items {
		mem.arena_free_all(scratch)
		arena := mem.arena_allocator(scratch)
		document := db_document(db, &item.profile, item.scope, &item.identity, arena) or_return
		item_keys(&r.keys[i], document, arena) or_return
	}
	return .None
}

@(private)
instance_of :: proc(row: ^Row) -> Instance {
	return {
		identity = row.identity,
		profile = row.profile,
		scope = row.scope,
		binding = row.binding,
		display_name = row.meta.label,
		revision = row.revision,
		workflow_scope = row.meta.workflow_scope,
		env = row.meta.env,
	}
}

@(private)
row_key :: proc(row: ^Row) -> d.Key {
	return {text_string(&row.profile), row.scope, text_string(&row.identity)}
}

@(private)
listed :: proc(target: Target, op: Operation, row: ^Row) -> bool {
	if row.deleted || text_string(&row.profile) != target.profile || row.scope != target.scope { return false }
	if op.has_workflow && text_string(&row.binding.workflow) != op.workflow { return false }
	if op.has_workflow_scope && row.meta.workflow_scope != op.workflow_scope { return false }
	return !op.has_after || text_string(&row.identity) > op.after
}

@(private)
list_page :: proc(target: Target, op: Operation, rows: []Row, r: ^Result) {
	limit := len(rows) if op.all else (op.limit if op.has_limit else PAGE_LIMIT)
	// Rows arrive in bytewise (profile, scope, identity) order.
	count := 0
	for &row in rows {
		if !listed(target, op, &row) { continue }
		count += 1
		if count > limit { break }
	}
	r.has_more = count > limit
	shown := min(count, limit)
	if shown == 0 { return }
	items, err := make([]Instance, shown, r.allocator)
	if err != nil {
		r.error, r.has_more = .Resource, false
		return
	}
	at := 0
	for &row in rows {
		if at == shown { break }
		if !listed(target, op, &row) { continue }
		items[at] = instance_of(&row)
		at += 1
	}
	r.items = items
}

@(private)
result_drop :: proc(r: ^Result) {
	if r.items != nil { delete(r.items, r.allocator) }
	if r.keys != nil { delete(r.keys, r.allocator) }
	r.items, r.keys, r.has_more = nil, nil, false
}

// The one domain operation. The caller has admitted the adapter and supplies
// only the launch target and borrowed request values. Every denial leaves the
// published image unchanged.
execute :: proc(target: Target, op: Operation, allocator := context.allocator) -> (r: Result) {
	r.allocator = allocator
	if !path_ok(target.root) || !public_id(target.profile) || !operation_ok(op) {
		r.error = .Invalid_Input
		return
	}
	// Admission happens before any lock and never changes the store.
	binding: Binding
	if op.verb == .Create && op.admit == nil {
		binding, r.error = admit_definition(op.definition, op.workflow, allocator)
		if r.error != .None { return }
	}
	dir, device, why := open_root(target.root)
	if why != .None {
		r.error = why
		return
	}
	defer _ = close_fd(dir)
	if op.pin != nil {
		meta, ok := fd_meta(dir)
		if !ok || meta.device != op.pin.device || meta.inode != op.pin.inode {
			r.error = .Unsafe
			return
		}
	}
	workspace, workspace_err := make([]u8, CONFIGURATION_ARENA, allocator)
	if workspace_err != nil {
		r.error = .Resource
		return
	}
	defer {
		mem.zero_explicit(raw_data(workspace), len(workspace))
		delete(workspace, allocator)
	}
	scratch: mem.Arena
	mem.arena_init(&scratch, workspace)
	mutation := op.verb == .Create || op.verb == .Update || op.verb == .Remove
	if mutation {
		if r.error = lock_writer(dir); r.error != .None { return }
	}
	// Closing the descriptor releases the lock.

	image: []u8
	image, r.error = read_image(dir, device, allocator)
	if r.error != .None { return }
	defer delete(image, allocator)
	db: rawptr
	version := 2
	rows, rows_err := make([dynamic]Row, 0, 0, allocator)
	if rows_err != nil {
		r.error = .Resource
		return
	}
	defer delete(rows)
	defer if db != nil { _ = sqlite3_close(db) }
	if image != nil {
		db, version, r.error = db_from_image(image)
		if r.error != .None { return }
		if r.error = db_rows(db, version, &rows); r.error != .None { return }
	}
	if op.verb == .List {
		list_page(target, op, rows[:], &r)
		if r.error == .None && db != nil && has_configurations(version) {
			if r.error = read_keys(db, &r, &scratch); r.error != .None { result_drop(&r) }
		}
		return
	}

	want := d.Key{target.profile, target.scope, op.identity}
	found := -1
	for &row, i in rows {
		if d.same_key(row_key(&row), want) {
			// A selector constraint never broadens visibility.
			constrained := (op.verb == .Show || op.verb == .Remove) && op.has_workflow_scope
			if constrained && (row.deleted || row.meta.workflow_scope != op.workflow_scope) { break }
			found = i
			break
		}
	}
	prior: d.Record(Binding, Stored_Meta)
	if found >= 0 {
		row := &rows[found]
		prior = {status = .Deleted if row.deleted else .Live, revision = row.revision, binding = row.binding, name = row.meta}
	}
	verb: d.Verb
	#partial switch op.verb {
	case .Create: verb = .Create
	case .Show: verb = .Show
	case .Update: verb = .Update
	case .Remove: verb = .Remove
	}
	requested: Stored_Meta
	requested.label, _ = text_make(op.display_name)
	// A supplied workflow or a changed selector resolves the resulting pair afresh.
	rebind := op.verb == .Update && op.admit != nil && prior.status == .Live &&
		(op.has_workflow || (op.has_workflow_scope && op.workflow_scope != prior.name.workflow_scope))
	request := d.Request(Binding, Stored_Meta) {
		verb = verb, expected = op.expected, binding = binding, name = requested,
		expectation = op.expectation, rebind = rebind,
	}
	next, reason, effect := d.step(prior, request, len(rows))
	switch reason {
	case .None:
	case .Already_Exists: r.error = .Already_Exists
	case .Not_Found: r.error = .Not_Found
	case .Stale: r.error = .Stale
	case .Limit: r.error = .Limit
	}
	if reason != .None {
		if reason == .Not_Found && op.verb == .Show && prior.status == .Deleted { r.revision = prior.revision }
		return
	}

	if op.remove_if_idle && effect == .Tombstone && has_executions(version) {
		key, _ := text_make(op.identity)
		profile, _ := text_make(target.profile)
		r.error = execution_idle(db, &profile, target.scope, &key, allocator)
		if r.error != .None {return}
	}

	// Admission follows the existence and revision checks and precedes any write.
	incompatible := false
	if op.admit != nil && (effect == .Install || rebind) {
		workflow := op.workflow
		selector := op.workflow_scope
		if rebind {
			if !op.has_workflow { workflow = text_string(&prior.binding.workflow) }
			if !op.has_workflow_scope { selector = prior.name.workflow_scope }
		}
		next.binding, r.error = op.admit(op.admit_ctx, workflow, selector)
		if r.error != .None { return }
		incompatible = rebind && next.binding != prior.binding
	}

	row: Row
	row.profile, _ = text_make(target.profile)
	row.identity, _ = text_make(op.identity)
	row.scope = target.scope
	row.deleted = next.status == .Deleted
	row.revision = next.revision
	row.binding, row.meta = next.binding, next.name
	// Merge the patch only after existence and revision were accepted.
	if effect == .Install {
		launch: Workflow_Scope = .User if target.scope == .User else .Project
		row.meta.workflow_scope = op.workflow_scope if op.has_workflow_scope else launch
		empty: d.Env
		if !d.env_merge(&empty, op.env, &row.meta.env) {
			r.error = .Limit
			return
		}
	} else if effect == .Rename {
		old := prior.name
		same := !op.has_workflow || text_string(&prior.binding.workflow) == op.workflow
		row.meta = old
		row.meta.label = d.keep_or(old.label, requested.label, op.keep_name)
		amended: d.Amend_Result
		if rebind {
			if op.has_workflow_scope { row.meta.workflow_scope = op.workflow_scope }
			if !d.env_merge(&old.env, op.env, &row.meta.env) { amended = .Limit }
		} else {
			amended = d.amend(&old.env, op.env, old.workflow_scope, op.has_workflow_scope, op.workflow_scope, same, &row.meta.env)
		}
		switch amended {
		case .None:
		case .Rebinding:
			r.error = .Unsupported
			return
		case .Limit:
			r.error = .Limit
			return
		}
	}
	// The merged document is complete and bounded before any write.
	arena := mem.arena_allocator(&scratch)
	document, prior_document: string
	if db != nil && has_configurations(version) {
		prior_document, r.error = db_document(db, &row.profile, row.scope, &row.identity, arena)
		if r.error != .None { return }
	}
	if effect == .Install { document, r.error = configuration_merge("", op.configuration, arena) }
	if effect == .Rename { document, r.error = configuration_merge(prior_document, op.configuration, arena) }
	if r.error != .None { return }
	// Reserve the answer before any publication.
	items: []Instance
	keys: []Item_Keys
	// Ownership moves to the result only on success.
	defer if keys != nil && raw_data(r.keys) != raw_data(keys) { delete(keys, allocator) }
	if effect != .Tombstone {
		alloc_err: mem.Allocator_Error
		items, alloc_err = make([]Instance, 1, allocator)
		if alloc_err != nil {
			r.error = .Resource
			return
		}
		items[0] = instance_of(&row)
		shown := document if effect != .None else prior_document
		if shown != "" {
			keys, alloc_err = make([]Item_Keys, 1, allocator)
			r.error = .Resource if alloc_err != nil else item_keys(&keys[0], shown, arena)
			if r.error != .None {
				delete(items, allocator)
				return
			}
		}
	}
	if effect == .None {
		r.items, r.keys = items, keys
		return
	}
	if db == nil {
		db, r.error = db_create()
	} else if version == 1 {
		// Rebuild an older image in the current format before the guarded write.
		converted, why_create := db_create()
		r.error = why_create
		for &old in rows {
			if r.error != .None { break }
			if !db_write(converted, &old, false, false, 0) { r.error = .IO }
		}
		_ = sqlite3_close(db)
		db = converted
		version = 2
	}
	if r.error == .None && !db_write(db, &row, found >= 0, prior.status == .Deleted, prior.revision) {
		r.error = .IO
	}
	if r.error == .None && effect == .Tombstone && has_executions(version) && !db_retire(db, &row.profile, row.scope, &row.identity) {
		r.error = .IO
	}
	if r.error == .None && incompatible && has_executions(version) {
		r.error = db_rebind(db, &row.profile, row.scope, &row.identity, allocator)
	}
	// An older image gains the table only when a document must be stored.
	if r.error == .None && !has_configurations(version) && document != "" {
		if db_add_configurations(db, version) {
			version = 5 if has_executions(version) else 4
		} else {
			r.error = .IO
		}
	}
	// Delete and recreate clear the private document.
	if r.error == .None && has_configurations(version) && !db_set_document(db, &row.profile, row.scope, &row.identity, document) {
		r.error = .IO
	}
	if r.error == .None { r.error = publish_db(dir, db) }
	if r.error != .None {
		delete(items, allocator)
		return
	}
	r.items, r.keys = items, keys
	if effect == .Tombstone {
		r.removed = true
		r.identity = row.identity
		r.revision = row.revision
	}
	return
}
