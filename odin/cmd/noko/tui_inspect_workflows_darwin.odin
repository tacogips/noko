#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
import catalog "../../catalog"
import dc "../../definitioncli"
import pkglocal "../../pkgstore/local"
import tui "../../tui"
import tc "../../tuicontrol"
import wf "../../workflowcli"

@(private)
Inspect_Workflows_View :: struct {
	stamp: tc.Inspect_Stamp,
	stop: tui.Inspect_Stop,
	page: ^tui.Inspect_Page,
	owner: ^catalog.Owner,
	identity: [8]u64,
	scope: string,
	status: tui.Inspect_Status,
}

@(private)
inspect_catalog_status :: proc(why: catalog.Error) -> tui.Inspect_Status {
	#partial switch why {
	case .None: return .Ready
	case .Busy: return .Busy
	case .Missing, .Invalid_Cursor, .Stale_Cursor: return .Removed
	case .Write_Failed, .Out_Of_Memory: return .Failed
	}
	return .Refused
}

@(private)
inspect_catalog_identity :: proc(owner: ^catalog.Owner, root: catalog.Verified_Root) -> [8]u64 {
	id := [8]u64{root.config_device, root.config_inode, root.device, root.inode, 0, 0, 0, 0}
	if owner != nil {
		id[4], id[5] = owner.identity.device, owner.identity.inode
		copy(mem.slice_to_bytes(id[6:8]), owner.root.authority[:])
	}
	return id
}

@(private)
inspect_workflows :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return .Failed}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	access, found := visible_catalog_root("")
	if found == .Refused {return .Refused}
	owner: catalog.Owner
	opened := false
	status := tui.Inspect_Status.Ready
	if found == .Ready {
		why: catalog.Error
		owner, why = visible_catalog_open(access, "", inspection = true)
		opened = why == .None
		if !opened && !(why == .Missing && access.fallback) {
			status = .Refused if why == .Missing else inspect_catalog_status(why)
		}
	}
	if status == .Ready {
		v := Inspect_Workflows_View{stamp = stamp, stop = stop, page = page, owner = &owner if opened else nil,
			scope = "HOME workflow catalog" if access.fallback else "Explicit workflow catalog"}
		v.identity = inspect_catalog_identity(v.owner, access.root)
		status = inspect_workflow_read(&v)
		if status == .Ready || status == .Empty {
			if tui.inspect_stopped(stop) {status = .Refused}
			else {status = inspect_workflow_root_current(found, access, v.owner, status)}
		}
	}
	if opened {
		quarantined := owner.quarantined
		state, err := catalog.close_checked(&owner)
		if state == .Retained {_ = catalog.close(&owner)}
		if err != .None || quarantined {status = .Failed}
	}
	if found == .Ready && !catalog_close_root_checked(access.root) {status = .Failed}
	return status
}

@(private)
inspect_workflow_root_current :: proc(before: Catalog_Found, access: Catalog_Access, owner: ^catalog.Owner, status: tui.Inspect_Status) -> tui.Inspect_Status {
	again, found := visible_catalog_root("")
	if found == .Refused {return .Refused}
	if found != .Ready {return status if found == before else .Removed}
	same := before == found && again.fallback == access.fallback &&
		inspect_catalog_identity(nil, again.root) == inspect_catalog_identity(nil, access.root)
	if same && owner == nil {
		absent := proc(fd: i32, name: cstring) -> bool {
			meta: posix.stat_t
			return posix.fstatat(posix.FD(fd), name, &meta, {.SYMLINK_NOFOLLOW}) != .OK &&
				posix.errno() == .ENOENT
		}
		same = absent(again.root.config_fd, "catalog.authority") && absent(again.root.store_fd, "catalog.sqlite")
	}
	if same && owner != nil {
		db, auth: posix.stat_t
		same = posix.fstatat(posix.FD(again.root.store_fd), "catalog.sqlite", &db, {.SYMLINK_NOFOLLOW}) == .OK &&
			posix.fstatat(posix.FD(again.root.config_fd), "catalog.authority", &auth, {.SYMLINK_NOFOLLOW}) == .OK &&
			u64(db.st_dev) == owner.identity.device && u64(db.st_ino) == owner.identity.inode &&
			u64(auth.st_dev) == owner.reservation.device && u64(auth.st_ino) == owner.reservation.inode
	}
	if !catalog_close_root_checked(again.root) {return .Failed}
	return status if same else .Removed
}

@(private)
inspect_workflow_read :: proc(v: ^Inspect_Workflows_View) -> tui.Inspect_Status {
	if tui.inspect_stopped(v.stop) {return .Refused}
	request := wf.Request{verb = .List, scope = .Auto}
	caller := workflow_cli_caller(request)
	h: Visible_Workflow_Host
	if !visible_workflow_init(&h, caller, request.scope) {return .Refused}
	problem, why := with_visible_list(v.owner, caller, &h, request, context.allocator, v, inspect_workflow_rows)
	if why != .None {return inspect_catalog_status(why)}
	if problem == "Out_Of_Memory" {return .Failed}
	if problem != "" {return .Refused}
	return v.status
}

@(private)
inspect_workflow_key :: proc(v: ^Inspect_Workflows_View, row: Visible_List_Item) -> tc.Inspect_Key {
	meta := row.record
	key := tc.inspect_key(.Workflow, meta.id)
	key.identity, key.revision, key.digest = v.identity, meta.revision, row.revision
	hash: sha2.Context_256
	sha2.init_256(&hash)
	flags := [4]u8{u8(meta.source_kind), u8(meta.source_scope), u8(meta.active), u8(meta.claimed)}
	sha2.update(&hash, flags[:])
	sha2.update(&hash, transmute([]u8)meta.source_store_root)
	separator := [1]u8{0}
	sha2.update(&hash, separator[:])
	sha2.update(&hash, transmute([]u8)meta.source_package)
	if p := row.package_row; p != nil {
		sha2.update(&hash, p.authority[:])
		ids := [8]u64{p.store_identity.device, p.store_identity.inode, p.guard_identity.device, p.guard_identity.inode,
			p.lock_root_identity.device, p.lock_root_identity.inode, p.database_identity.device, p.database_identity.inode}
		sha2.update(&hash, mem.slice_to_bytes(ids[:]))
	}
	sha2.final(&hash, key.provenance[:])
	return key
}

@(private)
inspect_workflow_label :: proc(v: ^Inspect_Workflows_View, row: wf.Record_Meta) -> string {
	if row.source_kind == .User {return v.scope}
	return "HOME package" if row.source_scope == .User else "Project package"
}

@(private)
inspect_workflow_rows :: proc(user: rawptr, rows: []Visible_List_Item, host: ^Visible_Workflow_Host) -> string {
	v := (^Inspect_Workflows_View)(user)
	stamp := v.stamp
	target := stamp.subject
	v.status = .Removed
	if target.kind == .None {
		if stamp.cursor < 0 || stamp.cursor > i64(len(rows)) {return ""}
		if stamp.cursor > 0 && target.identity != v.identity {return ""}
		start := int(stamp.cursor)
		end := min(len(rows), start + 100)
		for row in rows[start:end] {
			if tui.inspect_stopped(v.stop) {return ""}
			inspect_item(v.page, inspect_workflow_key(v, row), "%s  %s  %s", row.record.id,
				inspect_workflow_label(v, row.record), "active" if row.record.active else "deactivated")
		}
		if end < len(rows) {
			more := tc.inspect_key(.More)
			more.identity = v.identity
			tui.inspect_add(v.page, "More workflows", more, i64(end))
		}
		v.status = .Ready
		return ""
	}
	for row in rows {
		if row.record.id != tc.inspect_id(&target) {continue}
		want := target
		want.kind, want.number, want.other = .Workflow, 0, 0
		if want != inspect_workflow_key(v, row) {return ""}
		v.status = inspect_workflow_detail(v, row.record)
		if v.status != .Ready || tui.inspect_stopped(v.stop) {break}
		current: pkglocal.Visible_Read
		defer pkglocal.visible_read_destroy(&current)
		from_user := row.record.source_kind == .User
		package_row, problem := visible_package_lookup(host, &current, .Auto, row.record.id, from_user)
		if problem != "" {
			v.status = .Refused
		} else if !from_user && (package_row == nil || row.package_row == nil ||
			!pkglocal.same_visible_workflow(package_row^, row.package_row^)) {
			v.status = .Removed
		}
		break
	}
	return ""
}

@(private)
inspect_workflow_detail :: proc(v: ^Inspect_Workflows_View, row: wf.Record_Meta) -> tui.Inspect_Status {
	if tui.inspect_stopped(v.stop) {return .Refused}
	key := v.stamp.subject
	inspect_line(v.page, "%s  %s  %s", row.id, inspect_workflow_label(v, row),
		"active" if row.active else "deactivated")
	if row.source_kind == .Package {
		if key.kind != .Workflow {return .Refused}
		inspect_line(v.page, "Package %s  revision %d", row.source_package, row.revision)
		tui.inspect_add(v.page, "User version history unavailable for this package")
		return .Ready
	}
	history, err := inspection_history(v.owner, row.id, context.allocator)
	defer catalog.release_definition_cli_history(&history)
	if err != .None {return inspect_catalog_status(err)}
	if tui.inspect_stopped(v.stop) {return .Refused}
	inspect_line(v.page, "Current version %d", history.cursor)
	if key.kind == .Comparison {
		equal, compare_error := inspection_compare(v.owner, &history, row.id, key.number, key.other, context.allocator)
		if compare_error != .None {return inspect_catalog_status(compare_error)}
		inspect_line(v.page, "Version %d and version %d  %s", key.number, key.other, "equal" if equal else "unequal")
		return .Ready
	}
	if key.kind == .Workflow {
		key.kind = .Versions
		tui.inspect_add(v.page, "Versions", key)
		key.kind = .Compare_From
		tui.inspect_add(v.page, "Compare versions", key)
		return .Ready
	}
	if key.kind != .Versions && key.kind != .Compare_From && key.kind != .Compare_To {return .Refused}
	if key.kind == .Compare_To {
		if _, found := dc.find(history.rows[:], row.id, key.number, .Listed); !found {return .Removed}
	}
	versions: [dc.VERSIONS_DEFAULT_LIMIT + 1]i64
	count, found := inspection_versions(&history, row.id, v.stamp.cursor, versions[:])
	if !found {return .Removed}
	// The two header lines fit alongside a complete page of version rows.
	limit := dc.VERSIONS_DEFAULT_LIMIT
	for version in versions[:min(count, limit)] {
		mark := "  current" if version == history.cursor else ""
		#partial switch key.kind {
		case .Compare_From:
			choice := key
			choice.kind, choice.number = .Compare_To, version
			inspect_item(v.page, choice, "From version %d%s", version, mark)
		case .Compare_To:
			choice := key
			choice.kind, choice.other = .Comparison, version
			inspect_item(v.page, choice, "To version %d%s", version, mark)
		case .Versions: inspect_line(v.page, "Version %d%s", version, mark)
		case: return .Refused
		}
	}
	if count > limit {tui.inspect_add(v.page, "More versions", tc.inspect_key(.More), versions[limit - 1])}
	return .Ready
}
