#+build darwin
package instances

// One coherent read for a screen: the live instances of both scopes of a
// profile and, for one of them, its environment names, document key names and
// runs, all from one validated image. Nothing is locked, written or repaired,
// and no environment value leaves. Scratch owned here is wiped on release.
// SQLite's internal pages are not.

import "core:mem"
import d "decision"

// The instance whose detail the view carries.
View_Want :: struct {
	set:      bool,
	scope:    Scope,
	identity: string, // borrowed for the call
}

// Owned by the caller. Release exactly once with view_release. On an error
// nothing but the error is filled.
View :: struct {
	allocator:   mem.Allocator,
	error:       Error,
	items:       []Instance, // user scope first, then bytewise identity; env empty
	found:       bool, // the wanted key is live
	selected:    int, // its index in items when found
	environment: Env, // names of the wanted instance, every value empty
	keys:        Item_Keys,
	history:     []Execution, // runs not retired, in admission order
}

view_release :: proc(v: ^View) {
	if v.items != nil {delete(v.items, v.allocator)}
	if v.history != nil {delete(v.history, v.allocator)}
	v^ = {}
}

when ODIN_TEST {
	// Image reads made by this thread's views.
	@(private, thread_local)
	view_reads: int
	// Runs once a view of this thread holds its image.
	@(private, thread_local)
	view_after_read: proc()
	@(private, thread_local)
	view_root_close_test: ^Read_Close_Test
}

// pin is the store the caller first saw: an empty one is filled, and a root
// that is another directory is Unsafe before its image is read.
read_view :: proc(root, profile: string, want: View_Want, pin: ^Root_Pin, allocator := context.allocator) -> (v: View) {
	v.allocator = allocator
	if why := view_fill(root, profile, want, pin, &v); why != .None {
		view_release(&v)
		v.allocator, v.error = allocator, why
	}
	return
}

// Fill v from one image. The caller releases v on every outcome.
@(private = "file")
view_fill :: proc(root, profile: string, want: View_Want, pin: ^Root_Pin, v: ^View) -> Error {
	if !path_ok(root) || !public_id(profile) || (want.set && !public_id(want.identity)) {return .Invalid_Input}
	dir, device, why := open_root(root)
	if why != .None {return why}
	earlier := view_fill_image(dir, device, profile, want, pin, v)
	closed := close_fd(dir)
	when ODIN_TEST {
		if observed := view_root_close_test; observed != nil {
			observed.attempts += 1
			if closed {observed.successes += 1}
			if observed.force_failure {closed = false}
		}
	}
	if earlier != .None {return earlier}
	if !closed {return .IO}
	return .None
}

@(private = "file")
view_fill_image :: proc(dir: i32, device: u64, profile: string, want: View_Want, pin: ^Root_Pin, v: ^View) -> Error {
	// lifetime: backing outlives every use of scrub, all inside this call.
	backing := v.allocator
	scrub := mem.Allocator{procedure = wiping, data = &backing}
	if pin != nil {
		meta, ok := fd_meta(dir)
		if !ok {return .IO}
		if pin.inode == 0 {
			pin^ = {meta.device, meta.inode}
		} else if pin.device != meta.device || pin.inode != meta.inode {
			return .Unsafe
		}
	}
	when ODIN_TEST {view_reads += 1}
	image := read_image(dir, device, scrub) or_return
	defer delete(image, scrub)
	when ODIN_TEST {if view_after_read != nil {view_after_read()}}
	if image == nil {return .None}
	db, version := db_from_image(image) or_return
	defer _ = sqlite3_close(db)
	rows, rows_err := make([dynamic]Row, 0, 0, scrub)
	if rows_err != nil {return .Resource}
	defer delete(rows)
	db_rows(db, version, &rows) or_return

	// Rows arrive in bytewise (profile, scope, identity) order.
	count := 0
	for &row in rows {
		if listed({profile = profile, scope = row.scope}, {verb = .List}, &row) {count += 1}
	}
	if count == 0 {return .None}
	items, items_err := make([]Instance, count, v.allocator)
	if items_err != nil {return .Resource}
	v.items = items
	at := 0
	for &row in rows {
		if !listed({profile = profile, scope = row.scope}, {verb = .List}, &row) {continue}
		v.items[at] = instance_of(&row)
		v.items[at].env = {}
		if want.set && row.scope == want.scope && text_string(&row.identity) == want.identity {
			v.found, v.selected = true, at
			// The names borrow the row until env_merge has copied them.
			names: [d.ENV_MAX]Env_Var
			n, cursor := 0, 0
			for n < d.ENV_MAX {
				entry := d.env_next(&row.meta.env, &cursor) or_break
				names[n] = {name = entry.name}
				n += 1
			}
			none: Env
			if !d.env_merge(&none, names[:n], &v.environment) {return .Corrupt}
		}
		at += 1
	}
	if !v.found {return .None}
	item := &v.items[v.selected]
	if has_configurations(version) {
		workspace, workspace_err := make([]u8, CONFIGURATION_ARENA, scrub)
		if workspace_err != nil {return .Resource}
		defer delete(workspace, scrub)
		scratch: mem.Arena
		mem.arena_init(&scratch, workspace)
		arena := mem.arena_allocator(&scratch)
		document := db_document(db, &item.profile, item.scope, &item.identity, arena) or_return
		if document != "" {item_keys(&v.keys, document, arena) or_return}
	}
	if has_executions(version) {
		all, all_err := make([dynamic]Execution, 0, 0, v.allocator)
		if all_err != nil {return .Resource}
		defer delete(all)
		db_history(db, &item.profile, item.scope, &item.identity, &all) or_return
		kept := 0
		for run in all {
			if !run.retired {kept += 1}
		}
		if kept == 0 {return .None}
		history, history_err := make([]Execution, kept, v.allocator)
		if history_err != nil {return .Resource}
		v.history = history
		next := 0
		for run in all {
			if run.retired {continue}
			v.history[next] = run
			next += 1
		}
	}
	return .None
}
