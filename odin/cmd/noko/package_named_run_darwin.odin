#+build darwin
package main

import catalog "../../catalog"
import directrun "../../directrun"
import ph "../../planhost"
import pkglocal "../../pkgstore/local"
import runhost "../../runhost"

// The preflight read and host outlive these synchronous runhost callbacks.
Named_Run_State :: struct {
	catalog_state: Catalog_Run_State,
	access: Catalog_Access,
	root_open, catalog_present: bool,
	visible: ^Visible_Workflow_Host,
	preflight: ^pkglocal.Visible_Workflow,
	instance: [32]u8,
	package_owner: catalog.Owner,
	package_owner_open, guards_held: bool,
	guards: pkglocal.Visible_Guards,
}

// Check the current default binding even when no catalog existed at preflight.
// For an existing binding, the catalog writer remains held across publication.
@(private = "file")
named_catalog_bound :: proc(st: ^Named_Run_State) -> bool {
	if !st.access.fallback {return st.catalog_present}
	access, found := visible_catalog_root("")
	if found == .Absent {return !st.root_open}
	if found != .Ready {return false}
	same := st.root_open && access.root.device == st.access.root.device && access.root.inode == st.access.root.inode &&
	        access.root.config_device == st.access.root.config_device && access.root.config_inode == st.access.root.config_inode
	if same && !st.catalog_present {
		// An uninitialized default folder has no writer to hold.
		owner, err := visible_catalog_open(access, "")
		if err == .None {_ = catalog.close(&owner)}
		same = err == .Missing
	}
	return catalog_close_root_checked(access.root) && same
}

@(private = "file")
named_packages_current :: proc(st: ^Named_Run_State) -> runhost.Catalog_Status {
	observed: pkglocal.Visible_Read
	defer pkglocal.visible_read_destroy(&observed)
	selected, problem := visible_package_lookup(st.visible, &observed, .Auto, st.catalog_state.expected.id, st.preflight == nil, &st.guards)
	if problem != "" {return .Conflict}
	if st.preflight == nil {return .Ok if selected == nil else .Conflict}
	if selected == nil || !pkglocal.same_visible_workflow(st.preflight^, selected^) {return .Conflict}
	return .Ok
}

@(private = "file")
named_package_catalog_begin :: proc(st: ^Named_Run_State) -> runhost.Catalog_Status {
	if !st.catalog_present {return .Ok if named_catalog_bound(st) else .Conflict}
	owner, err := visible_catalog_open(st.access, "noko: run: ")
	if err != .None {return catalog_run_status(err)}
	st.package_owner = owner
	owner = {}
	st.package_owner_open = true
	return named_user_head_absent(st)
}

@(private = "file")
named_user_head_absent :: proc(st: ^Named_Run_State) -> runhost.Catalog_Status {
	caller := catalog.Caller{principal = "local", read = true}
	head, status := catalog.registry_detail(&st.package_owner, caller, st.preflight.id, false, context.allocator)
	catalog.release_registry_detail(&head, context.allocator)
	if status == .Missing {return .Ok}
	return .Conflict if status == .None else catalog_run_status(status)
}

@(private = "file")
named_combined_release :: proc(ctx: rawptr) -> bool {
	st := (^Named_Run_State)(ctx)
	closed := true
	if st.guards_held {
		st.guards_held = false
		closed = pkglocal.visible_guards_release(&st.guards)
	}
	if st.package_owner_open {
		quarantined := st.package_owner.quarantined
		close_state, close_error := catalog.close_checked(&st.package_owner)
		st.package_owner_open = close_state == .Retained
		closed = close_error == .None && !quarantined && closed
	}
	return catalog_run_release(&st.catalog_state) && closed
}

@(private = "file")
named_combined_begin :: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
	st := (^Named_Run_State)(ctx)
	chosen: runhost.Catalog_Selected
	status: runhost.Catalog_Status
	if st.preflight == nil {
		if st.access.fallback {status = named_begin(&st.catalog_state, &chosen)}
		else {status = catalog_run_begin(&st.catalog_state, &chosen)}
	} else {
		status = named_package_catalog_begin(st)
	}
	if status == .Ok {
		if problem := pkglocal.visible_guards_take(st.visible.paths, &st.guards); problem != "" {status = .Conflict}
		else {
			st.guards_held = true
			status = named_packages_current(st)
		}
	}
	if status == .Ok && !named_catalog_bound(st) {status = .Conflict}
	if status != .Ok {
		return status if named_combined_release(st) else .Io
	}
	if st.preflight != nil {
		p := st.preflight
		chosen = {
			coord = {p.authority, p.id, p.generation},
			source = p.source, revision = p.revision, instance = st.instance,
		}
		catalog_run_pause(CATALOG_RUN_BEGIN_SELECTED)
	}
	out^ = chosen
	return .Ok
}

@(private = "file")
named_combined_revalidate :: proc(ctx: rawptr) -> runhost.Catalog_Status {
	st := (^Named_Run_State)(ctx)
	if !st.guards_held || !named_catalog_bound(st) {return .Conflict}
	if st.preflight == nil {
		if status := catalog_run_revalidate(&st.catalog_state); status != .Ok {return status}
	} else {
		if st.package_owner_open {
			if status := named_user_head_absent(st); status != .Ok {return status}
		}
		if catalog_run_probe(CATALOG_RUN_REVALIDATE_FAIL) {return .Conflict}
	}
	return named_packages_current(st)
}

@(private = "file")
named_storage_apart :: proc(st: ^Named_Run_State, path: string) -> bool {
	if st.root_open && !catalog_run_roots_apart(st.access.root, path) {return false}
	resolved, ok := package_real_path(path)
	if !ok {return false}
	defer delete(resolved)
	for p in st.visible.paths {
		if p.store_root == "" {continue}
		if catalog_run_nested(resolved, p.store_root) {return false}
		if st.root_open {
			for fd in ([2]i32{st.access.root.config_fd, st.access.root.store_fd}) {
				buffer: [CATALOG_PATH_BUF]u8
				root, present := catalog_run_fd_path(fd, &buffer)
				if !present || catalog_run_nested(root, p.store_root) {return false}
			}
		}
	}
	db := st.visible.env.db_path
	return db == "" || !catalog_run_nested(resolved, db)
}

named_combined_start :: proc(st: ^Named_Run_State, req: ^runhost.Request, completed: ^bool = nil,
                             reply: directrun.Run_Reply = .Default) -> int {
	if !named_storage_apart(st, req.root) {return named_failure(1, "store root refused")}
	st.catalog_state = {
		root = st.access.root,
		expected = {authority = req.snapshot.authority, id = req.snapshot.id, sequence = req.snapshot.sequence},
		inputs = ph.input_view(&req.inputs),
	}
	host := runhost.Catalog_Host{ctx = st, begin = named_combined_begin, revalidate = named_combined_revalidate, release = named_combined_release}
	// lifetime: req and host borrow caller storage through the synchronous start.
	code: int
	switch reply {
	case .Default: code = runhost.catalog_main(req^, &host, completed = completed)
	case .Named_JSON: code = runhost.named_json_main(req^, &host, named_json_write, nil, completed)
	}
	if !named_combined_release(st) && code == 0 {code = 1}
	if st.catalog_state.retained {_ = catalog_run_close_owner(&st.catalog_state)}
	return code
}
