#+build darwin
package localconfig

// A short-lived read guard over the active catalog member. The caller must
// release it before waiting on network or UI. It borrows the root spelling.
// Close is safe on an empty or previously released guard.
Selection_Guard :: struct {
	held: bool,
	legacy: Root_Store,
	adopted: Owner_Txn,
}

selection_guard_close :: proc(g: ^Selection_Guard) {
	if !g.held {return}
	if g.adopted.state != nil {owner_end(&g.adopted)}
	else {root_close(&g.legacy)}
	g^ = {}
}

// Locks the same catalog as catalog_change. Releasing the lock between a
// successful observation and a separate private write would allow an external
// profile switch to cross that write.
selection_guard_open :: proc(g: ^Selection_Guard, root: string, revision: i64, name: string, generation: u64) -> bool {
	if g.held {return false}
	g^ = {}
	current: Catalog
	if root_adopted(root) {
		if owner_begin(root, &g.adopted) != .Admit {return false}
		g.held = true
		shared_catalog(g.adopted.state, &current)
	} else {
		if root_open(root, &g.legacy) != .None {return false}
		g.held = true
		if root_adopted(root) || catalog_load(&g.legacy, &current) != .None {
			selection_guard_close(g)
			return false
		}
	}
	i, found := catalog_find(&current, name)
	if found && current.revision == revision && name_string(&current.active) == name &&
	   current.members[i].generation == generation {return true}
	selection_guard_close(g)
	return false
}
