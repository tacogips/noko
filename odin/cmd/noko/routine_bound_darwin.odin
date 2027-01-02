#+build darwin
package main

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import pdfcli "../../pdfcli"
import routine "../../routine"
import routinestore "../../routine/store"

@(private = "file")
Routine_Project :: struct {
	admission: Routine_Admission,
	project_fd: i32,
	binding: routine.Project_Binding,
	database: routine.File_Identity,
	cancel: u32,
}

@(private = "file")
routine_project_close :: proc(p: ^Routine_Project) -> bool {
	closed := routine_admission_close(&p.admission)
	if p.project_fd < 0 { return closed }
	fd := p.project_fd
	p.project_fd = -1
	return (posix.close(posix.FD(fd)) == .OK) && closed
}

@(private = "file")
routine_project_open :: proc(p: ^Routine_Project) -> bool {
	p.project_fd = -1
	a := &p.admission
	a.root = catalog_read_root() or_return
	a.has_root = true
	p.project_fd = catalog_project_directory()
	project: posix.stat_t
	if p.project_fd < 0 || posix.fstat(posix.FD(p.project_fd), &project) != .OK || !catalog_directory_allowed(project, true) { return false }
	p.binding = {
		project = routine_file_identity(project),
		config = {a.root.config_device, a.root.config_inode},
		store = {a.root.device, a.root.inode},
	}
	if !routine.project_binding_valid(p.binding) { return false }
	owner, err := catalog.open(a.root, .Existing, context.allocator)
	if err != .None { return false }
	a.owner, a.has_owner = owner, true
	// lifetime: project owns this word until routine_project_close releases the owner.
	a.owner.cancel = &p.cancel
	p.database = {owner.identity.device, owner.identity.inode}
	return owner.copy_role == .Project && routine.file_identity_valid(p.database) && routine_project_current(p)
}

@(private = "file")
routine_project_current :: proc(p: ^Routine_Project) -> bool {
	if intrinsics.atomic_load(&p.cancel) != 0 { return false }
	root := catalog_read_root() or_return
	source := catalog_project_directory()
	st, db: posix.stat_t
	same := source >= 0 && posix.fstat(posix.FD(source), &st) == .OK &&
		routine_file_identity(st) == p.binding.project &&
		(routine.File_Identity{root.config_device, root.config_inode}) == p.binding.config &&
		(routine.File_Identity{root.device, root.inode}) == p.binding.store &&
		posix.fstatat(posix.FD(root.store_fd), "catalog.sqlite", &db, {.SYMLINK_NOFOLLOW}) == .OK &&
		posix.S_ISREG(db.st_mode) && db.st_uid == posix.geteuid() && db.st_nlink == 1 &&
		transmute(u16)db.st_mode & 0o7777 == 0o600 && routine_file_identity(db) == p.database
	source_closed := source < 0 || posix.close(posix.FD(source)) == .OK
	return catalog_close_root_checked(root) && source_closed && same
}

@(private = "file")
routine_project_admit :: proc(p: ^Routine_Project, c: routine.Command, offer: Routine_Offer) {
	a := &p.admission
	caller := catalog.Caller{principal = ROUTINE_PRINCIPAL, read = true}
	detail, err := catalog.registry_detail(&a.owner, caller, c.workflow, false, context.allocator)
	if err != .None { return }
	eligible := !detail.head.claimed && detail.head.active && detail.head.sequence == c.sequence &&
		a.owner.root.authority == c.authority
	catalog.release_registry_detail(&detail, context.allocator)
	if eligible { routine_admit_open(a, ROUTINE_PRINCIPAL, c.authority, c.workflow, c.sequence, offer) }
}

@(private = "file")
Routine_Create_Fence :: struct {
	project: ^Routine_Project,
	root: string,
	directory: routine.File_Identity,
}

@(private = "file")
routine_create_fence :: proc(data: rawptr) -> bool {
	f := (^Routine_Create_Fence)(data)
	directory, err := routinestore.private_directory_identity(f.root)
	return err == .None && directory == f.directory && routine_project_current(f.project)
}

@(private = "file")
routine_bound_create :: proc(args: Routine_Args, p: ^Routine_Project) -> (result: routinestore.Snapshot, failure: routine.Error) {
	if !routine_project_open(p) || p.admission.owner.root.authority != args.command.authority { return {}, .Unapproved }
	dir := routinestore.private_directory_identity(args.root) or_return
	if dir == p.binding.project || dir == p.binding.config || dir == p.binding.store { return {}, .Unsafe }
	c := args.command
	c.binding, c.mode = p.binding, .Intent
	snap, found := routinestore.replay(args.root, ROUTINE_PRINCIPAL, args.request, c) or_return
	if found { return snap, .None }
	routine_project_admit(p, c, routine_offer(c.criteria, c.instruction))
	if !p.admission.admitted { return {}, .Unapproved }
	fence := Routine_Create_Fence{p, args.root, dir}
	return routinestore.apply_intent(args.root, args.request, c, routine_now(), &p.admission.link, dir, routine_create_fence, &fence)
}

@(private = "file")
Routine_Completion_Fence :: struct {
	project: ^Routine_Project,
	grant: ^Routine_Grant,
	scope: routine.Completion_Scope,
	checks: int,
	secret: []u8, // borrows the command's stack buffer until the synchronous write returns
}

@(private = "file")
routine_completion_fence :: proc(data: rawptr) -> bool {
	f := (^Routine_Completion_Fence)(data)
	when routinestore.FAULTS {
		f.checks += 1
		if f.checks == 3 && routine_bound_fault() == "bound-cancel-commit" {
			intrinsics.atomic_store(&f.project.cancel, 1)
		}
	}
	return routine_project_current(f.project) &&
		routine_grant_check(f.grant, posix.FD(f.project.admission.root.config_fd), f.secret, f.scope)
}

@(private = "file")
routine_bound_first :: proc(args: Routine_Args, p: ^Routine_Project, grant: ^Routine_Grant, secret: []u8,
	scope: ^routine.Completion_Scope) -> (result: routinestore.Snapshot, disposition: routinestore.Bound_Disposition, failure: routine.Error) {
	c := args.command
	if !routine_project_open(p) || p.admission.owner.root.authority != c.authority { return {}, .Refused, .Unapproved }
	config := posix.FD(p.admission.root.config_fd)
	if !routine_bound_barrier("bound-before-first-lock") || !routine_grant_open(grant, config) { return {}, .Refused, .Unapproved }
	prior, registry := routinestore.bound_record(args.root, c.target) or_return
	defer routinestore.destroy(&prior)
	if registry.directory == p.binding.project || registry.directory == p.binding.config || registry.directory == p.binding.store {
		return {}, .Refused, .Unsafe
	}
	scope^ = {
		project = p.binding, catalog_db = p.database, registry = registry,
		owner = ROUTINE_PRINCIPAL, target = c.target, request = args.request, workflow = c.workflow,
		grant_id = c.grant_id, expected = c.expected, sequence = c.sequence, authority = c.authority,
	}
	fence := Routine_Completion_Fence{project = p, grant = grant, scope = scope^, secret = secret}
	if routine_bound_fault() == "bound-cancel-first" { intrinsics.atomic_store(&p.cancel, 1) }
	if !routine_completion_fence(&fence) { return {}, .Refused, .Unapproved }
	write := routinestore.Bound_Write{
		scope = scope^, prior = prior.record, project = p.binding, catalog_db = p.database,
		fence = routine_completion_fence, data = &fence,
	}
	return routinestore.apply_bound(args.root, args.request, c, routine_now(), &write)
}

@(private = "file")
routine_bound_issue :: proc(args: Routine_Args, completed: routine.Record, approved: routine.Completion_Scope,
	first: ^Routine_Grant, secret: []u8, p: ^Routine_Project, second: ^Routine_Grant) -> string {
	if !routine_bound_barrier("bound-between-commits") { return "cancelled" }
	if !routine_project_open(p) { return "catalog-unavailable" }
	if p.binding != approved.project || p.database != approved.catalog_db ||
		p.admission.owner.root.authority != completed.link.authority { return "binding-changed" }
	config := posix.FD(p.admission.root.config_fd)
	if !routine_grant_open(second, config) || second.lock_id != first.lock_id || second.leaf_id != first.leaf_id {
		return "approval-unavailable"
	}
	current, registry, err := routinestore.bound_record(args.root, completed.id)
	if err != .None { return "routine-unavailable" }
	defer routinestore.destroy(&current)
	if routine_bound_fault() == "bound-cancel-second" { intrinsics.atomic_store(&p.cancel, 1) }
	fence := Routine_Completion_Fence{project = p, grant = second, scope = approved, secret = secret}
	if !routine_completion_fence(&fence) { return "approval-unavailable" }

	routine_project_admit(p, args.command, routine_offer(completed.criteria, completed.instruction))
	a := &p.admission
	if !routine_admission_finish(a) { return "release-failed" }
	if !a.admitted { return "catalog-conflict" }
	if !routine.may_issue(completed, current.record, approved, fence.scope, p.binding, p.database, registry, a.link) {
		return "binding-changed"
	}
	if !routine_completion_fence(&fence) { return "approval-unavailable" }
	if posix.unlinkat(config, ROUTINE_GRANT_LEAF, {}) != .OK || !routine_grant_sync(config) { return "consume-failed" }

	fault := routine_bound_fault()
	if fault == "bound-exit-after-consume" { os.exit(93) }
	if fault == "bound-fail-after-consume" { return "catalog-unavailable" }
	if !routine_bound_barrier("bound-before-setter") { return "cancelled" }
	if !routine_project_current(p) || !routine_grant_lock_current(second, config) { return "binding-changed" }
	if fault == "bound-cancel-setter" { intrinsics.atomic_store(&p.cancel, 1) }
	key := catalog.Snapshot{authority = completed.link.authority, id = completed.workflow, sequence = completed.link.sequence}
	routine_bound_trace("routine bound setter\n")
	result, toggled := catalog.set_activation(&a.owner, catalog.Caller{principal = catalog.ACTIVATION_OWNER, deactivate = true},
		catalog.Activation_Request{
			id = key.id, origin = key, has_origin = true, expected = key, has_expected = true,
			expected_active = true, has_expected_active = true, active = false,
		}, context.allocator)
	if fault == "bound-exit-after-setter" { os.exit(94) }
	if toggled == .In_Use { return "catalog-pinned" }
	if toggled == .Cancelled { return "cancelled" }
	if toggled == .Unknown { return "catalog-commit-unknown" }
	if toggled != .None || !result.changed || result.active || result.key != key { return "catalog-conflict" }
	return ""
}

@(private = "file")
routine_bound_effect :: proc(args: Routine_Args, completed: routine.Record, scope: routine.Completion_Scope,
	first: ^Routine_Grant, secret: []u8) -> string {
	project := Routine_Project{project_fd = -1}
	grant := routine_grant_empty()
	reason := routine_bound_issue(args, completed, scope, first, secret, &project, &grant)
	lock_closed := routine_grant_close(&grant)
	closed := routine_project_close(&project)
	if !lock_closed || !closed { return "release-failed" }
	return reason
}

@(private = "file")
routine_bound_output :: proc(record: routine.Record, effect, reason: string, replayed := false) -> int {
	v := routine_view_fields(record)
	created, updated, completed: [routine.UTC_BYTES]u8
	if !routine.format_utc(record.created_ms, &created) || !routine.format_utc(record.updated_ms, &updated) {
		return routine_fail(.Corrupt)
	}
	v.created, v.updated = string(created[:]), string(updated[:])
	if v.has_completed {
		if !routine.format_utc(record.completed_ms, &completed) { return routine_fail(.Corrupt) }
		v.completed = string(completed[:])
	}
	revision, schedule, every: [32]u8
	v.revision = fmt.bprintf(revision[:], "%d", record.revision)
	v.schedule = fmt.bprintf(schedule[:], "*/%d * * * *", record.step_minutes)
	v.every = fmt.bprintf(every[:], "%dm", record.step_minutes)

	// A decoded record is bounded. Each user byte costs at most six output
	// bytes, and all generated fields plus the fixed framing fit in 1024.
	text_bytes := len(v.name) + len(v.task) + len(v.workflow) + len(v.criteria) + len(v.note)
	b, alloc_err := strings.builder_make(0, 1024 + 6 * text_bytes)
	if alloc_err != nil { return routine_fail(.Out_Of_Memory) }
	defer strings.builder_destroy(&b)
	routine_json_open(&b, v)
	if effect != "" {
		routine_json_member(&b, "workflowDeactivation", effect)
		if reason != "" { routine_json_member(&b, "workflowDeactivationReason", reason) }
		strings.write_string(&b, `,"replayed":true` if replayed else `,"replayed":false`)
	}
	strings.write_byte(&b, '}')
	return routine_emit(&b)
}

@(private = "file")
routine_bound_unreleased :: proc() -> int {
	_ = pdfcli.write_all(.Err, "noko: routine: committed-unreleased\n")
	return 1
}

@(private)
routine_bound_main :: proc(args: Routine_Args) -> int {
	project := Routine_Project{project_fd = -1}
	if args.intent {
		snap, err := routine_bound_create(args, &project)
		closed := routine_project_close(&project)
		defer routinestore.destroy(&snap)
		if err != .None {
			if snap.backing != nil { return routine_bound_unreleased() }
			return routine_fail(.Storage if !closed else err)
		}
		if !closed { return routine_bound_unreleased() }
		return routine_bound_output(snap.record, "", "")
	}

	replay, found, err := routinestore.replay_bound(args.root, args.request, args.command)
	defer routinestore.destroy(&replay)
	if err != .None { return routine_fail(err) }
	if found { return routine_bound_output(replay.record, "unknown", "", true) }

	secret: [66]u8
	defer mem.zero_explicit(raw_data(secret[:]), len(secret))
	if !routine_grant_pipe(&secret) { return routine_fail(.Unapproved) }
	grant := routine_grant_empty()
	scope: routine.Completion_Scope
	snap, disposition, failure := routine_bound_first(args, &project, &grant, secret[:64], &scope)
	defer routinestore.destroy(&snap)
	// Unlock before releasing the catalog, retaining both descriptors so a
	// replacement cannot reuse either identity between the two decisions.
	unlocked := grant.leaf_fd < 0 || routine_grant_unlock(&grant)
	if !unlocked || disposition != .FreshCommitted {
		unlocked = routine_grant_close(&grant) && unlocked
	}
	closed := routine_project_close(&project)
	if disposition == .Committed_Unreleased || (disposition == .FreshCommitted && (!closed || !unlocked)) {
		_ = routine_grant_close(&grant)
		return routine_bound_unreleased()
	}
	if failure != .None {
		// An identical child can have committed while this one was acquiring
		// custody. This read cannot re-arm any effect.
		retry, now_found, replay_err := routinestore.replay_bound(args.root, args.request, args.command)
		defer routinestore.destroy(&retry)
		if replay_err != .None { return routine_fail(replay_err) }
		if now_found { return routine_bound_output(retry.record, "unknown", "", true) }
		return routine_fail(.Storage if !closed || !unlocked else failure)
	}
	if !closed || !unlocked { return routine_bound_unreleased() }
	if !routine.completion_can_issue(disposition) { return routine_bound_output(snap.record, "unknown", "", disposition == .Replay) }

	reason := routine_bound_effect(args, snap.record, scope, &grant, secret[:64])
	if !routine_grant_close(&grant) { return routine_bound_unreleased() }
	effect := "deactivated" if reason == "" else "unknown" if reason == "catalog-commit-unknown" else "failed"
	return routine_bound_output(snap.record, effect, reason)
}

@(private = "file")
routine_bound_fault :: proc() -> string {
	when routinestore.FAULTS { return string(posix.getenv("NOKO_ROUTINE_FAULT")) }
	return ""
}

@(private = "file")
routine_bound_trace :: proc(text: string) {
	when routinestore.FAULTS { _ = pdfcli.write_all(.Err, text) }
}

// A fault build can stage one edge with a ready/continue pipe pair. Both FDs
// belong to the parent fixture and disappear when this child exits.
@(private = "file")
routine_bound_barrier :: proc(edge: string) -> bool {
	when routinestore.FAULTS {
		if routine_bound_fault() != edge { return true }
		ready := routine_u32(string(posix.getenv("NOKO_ROUTINE_READY_FD"))) or_return
		resume := routine_u32(string(posix.getenv("NOKO_ROUTINE_RESUME_FD"))) or_return
		if ready < 3 || ready > u32(max(i32)) || resume < 3 || resume > u32(max(i32)) || ready == resume { return false }
		b: u8 = 1
		if posix.write(posix.FD(ready), &b, 1) != 1 { return false }
		wait := posix.pollfd{fd = posix.FD(resume), events = {.IN}}
		if posix.poll(&wait, 1, 5000) != 1 { return false }
		return posix.read(posix.FD(resume), &b, 1) == 1 && b == 1
	}
	return true
}
