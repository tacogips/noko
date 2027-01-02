#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import pkglocal "../../pkgstore/local"
import workflowcli "../../workflowcli"

VISIBLE_CONFLICT :: "ambiguous visible workflow ID"
VISIBLE_UNAVAILABLE :: "package workflow scope is unavailable"

// Only the command's cwd (or inspect's working directory) and HOME bind roots.
Visible_Workflow_Host :: struct {
	packages: Package_Store_Host,
	env: pkglocal.Env,
	paths: pkglocal.Visible_Paths,
	caller: workflowcli.Caller_Context,
	allocator: mem.Allocator,
}

visible_workflow_init :: proc(h: ^Visible_Workflow_Host, caller: catalog.Caller, scope: workflowcli.Scope, working_dir := "") -> bool {
	project_missing := false
	cwd, found := package_real_path(working_dir if working_dir != "" else ".", &project_missing)
	if !found {
		if working_dir == "" || !project_missing {return false}
		// The user verifier still needs an existing cwd. The absent requested
		// directory contributes no project scope, even from an installed cwd.
		cwd, found = package_real_path(".")
		if !found {return false}
	}
	home := ""
	if typed := string(posix.getenv("HOME")); strings.has_prefix(typed, "/") {
		if resolved, ok := package_real_path(typed); ok {home = resolved}
	}
	db := string(posix.getenv("NOKO_DB_PATH"))
	h.env = {cwd, home, package_database_path(db, home)}
	if (db != "" || home != "") && h.env.db_path == "" {return false}
	ok: bool
	h.paths, ok = pkglocal.visible_paths(h.env, scope != .Project, scope != .User && !project_missing)
	if !ok {return false}
	h.packages = {cwd = cwd, home = home}
	h.caller = {read = caller.read, source = caller.source, author = caller.author, delete = caller.delete,
	            project_store_root = h.paths[1].store_root}
	h.allocator = context.allocator
	return true
}

package_workflow_record :: proc(p: pkglocal.Visible_Workflow) -> workflowcli.Record_Meta {
	return {
		id = p.id, present = true, live = true, own_authority = true,
		source_kind = .Package, source_scope = .User if p.scope == pkglocal.SCOPE_USER else .Project,
		source_store_root = p.root, source_package = p.package_name,
		active = p.active, revision = p.generation,
	}
}

visible_package_read :: proc(h: ^Visible_Workflow_Host, out: ^pkglocal.Visible_Read, id: string, user_present: bool, held: ^pkglocal.Visible_Guards = nil) -> string {
	services := pkglocal.Services{ctx = &h.packages, verified = package_verified_service, verified_held = package_verified_held_service}
	return pkglocal.visible_read(out, h.env, h.paths, services, id, user_present, held)
}

// A named read first establishes whether an independent live user head exists.
// The same package observation is used by show, description, and named start.
visible_package_lookup :: proc(h: ^Visible_Workflow_Host, out: ^pkglocal.Visible_Read, scope: workflowcli.Scope, id: string, user_present: bool, held: ^pkglocal.Visible_Guards = nil) -> (selected: ^pkglocal.Visible_Workflow, problem: string) {
	if read_error := visible_package_read(h, out, id, user_present, held); read_error != "" {return nil, read_error}
	for &p in out.rows {
		if !workflowcli.is_visible(package_workflow_record(p), scope, h.caller) {continue}
		if user_present || selected != nil {return nil, VISIBLE_CONFLICT}
		selected = &p
	}
	return selected, ""
}
