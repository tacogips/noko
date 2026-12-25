#+build darwin
// The store guard and the one transaction that changes trees, receipts and the
// lockfile. The lockfile rename is the commit point.
package pkgstore_local

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import view "../../pkgview"

@(private)
Guard :: struct {
	store, file: i32,
}

@(private)
guard_release :: proc(g: ^Guard) {
	close_fd(g.file)
	close_fd(g.store)
	g^ = {-1, -1}
}

// Take the store guard. Only an exclusive guard may create the store.
@(private)
guard_take :: proc(paths: Paths, exclusive: bool, seam: ^Atomic_Test_Seam = nil) -> (g: Guard, present: bool, err: string) {
	g = {-1, -1}
	fd: i32
	found: Stat_Result
	if exclusive && strings.has_suffix(paths.store_root, "/.noko/packages") {
		fd, found = open_managed_root(paths.store_root, true, seam)
	} else {
		fd, found = open_dir(paths.store_root, exclusive)
	}
	if found == .Absent {return g, false, ""}
	if found != .Found {return g, false, "unsafe package store"}
	g.store = fd
	flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if exclusive {flags += {.CREAT, .RDWR}}
	g.file = i32(posix.openat(posix.FD(g.store), GUARD_NAME, flags, private_mode(0o600)))
	if g.file < 0 {
		absent := c_errno()^ == ENOENT
		guard_release(&g)
		return g, false, "" if absent else "unsafe package store guard"
	}
	operation: i32 = LOCK_EXCLUSIVE if exclusive else LOCK_SHARED
	if c_flock(g.file, operation | LOCK_NONBLOCK) != 0 {
		guard_release(&g)
		return g, false, "package store is busy"
	}
	return g, true, ""
}

// Whether an interrupted transaction blocks the store.
@(private)
journal_pending :: proc(paths: Paths) -> bool {
	dir, found := open_dir(paths.store_root)
	if found == .Absent {return false}
	if found != .Found {return true}
	defer close_fd(dir)
	_, result := stat_at(dir, JOURNAL_NAME)
	return result != .Absent
}

@(private)
Upsert :: struct {
	candidate: Candidate,
	entry:     Entry,
}

@(private)
Plan :: struct {
	before:        Lockfile,
	upserts:       []Upsert,
	removal:       string, // "" removes nothing
	preserve_lock: bool,
}

@(private)
Undo :: struct {
	key:            string,
	had_tree:       bool,
	tree_identity:  Meta,
	installed:      bool,
	receipt:        []u8,
	had_receipt:    bool,
}

@(private)
backup_name :: proc(key: string) -> string {
	return fmt.aprintf(".old-%s", key)
}

@(private)
roll_back :: proc(store_fd, admissions: i32, undo: []Undo, seam: ^Atomic_Test_Seam = nil) -> bool {
	ok := true
	#reverse for u in undo {
		file := fmt.aprintf("%s.json", u.key)
		removed := true
		if u.installed {removed = remove_tree_checked(store_fd, u.key)}
		if !removed {ok = false}
		if u.had_tree {
			if seam != nil {seam.saw_backup_restore = true}
			backup, backup_state := stat_at(store_fd, backup_name(u.key))
			identity_ok := backup_state == .Found && is_dir(backup) && backup.device == u.tree_identity.device && backup.inode == u.tree_identity.inode
			if !removed || !identity_ok || (seam != nil && seam.fail_backup_restore) || !rename_at(store_fd, backup_name(u.key), store_fd, u.key) {ok = false}
		}
		if u.had_receipt {
			if write_atomic(admissions, file, u.receipt, 0o600, seam) != .Confirmed {ok = false}
		} else {
			if posix.unlinkat(posix.FD(admissions), cstr(file), {}) != .OK && c_errno()^ != ENOENT {ok = false}
		}
		data, found := read_at(admissions, file)
		if u.had_receipt {
			if found != .Found || string(data) != string(u.receipt) {ok = false}
		} else if found != .Absent {ok = false}
		tree_meta, tree := stat_at(store_fd, u.key)
		if (u.had_tree && (tree != .Found || !is_dir(tree_meta) || tree_meta.device != u.tree_identity.device || tree_meta.inode != u.tree_identity.inode)) || (!u.had_tree && tree != .Absent) {ok = false}
	}
	if posix.fsync(posix.FD(admissions)) != .OK {ok = false}
	if posix.fsync(posix.FD(store_fd)) != .OK {ok = false}
	return ok
}

// Move one installed tree and receipt aside and remember how to restore them.
@(private)
set_aside :: proc(store_fd, admissions: i32, key: string, undo: ^[dynamic]Undo) -> bool {
	u := Undo{key = key}
	data, result := read_at(admissions, fmt.aprintf("%s.json", key))
	if result == .Failed {return false}
	u.receipt, u.had_receipt = data, result == .Found
	tree_meta, tree := stat_at(store_fd, key)
	if tree == .Failed {return false}
	if tree == .Found {
		if !is_dir(tree_meta) {return false}
		u.tree_identity = tree_meta
		_, backup := stat_at(store_fd, backup_name(key))
		if backup != .Absent {return false}
		if !rename_at(store_fd, key, store_fd, backup_name(key)) {return false}
		u.had_tree = true
	}
	append(undo, u)
	return true
}

// Apply a plan under the exclusive guard. Any failure before the commit point
// restores the previous trees and receipts and leaves the lockfile alone.
@(private)
commit :: proc(w: ^Work, paths: Paths, plan: Plan, seam: ^Atomic_Test_Seam = nil) -> string {
	lock_fd: i32
	lock_found: Stat_Result
	store_parent, _ := parent_of(paths.store_root)
	if paths.scope == SCOPE_USER && paths.lock_root == store_parent && strings.has_suffix(paths.store_root, "/.noko/packages") {
		lock_fd, lock_found = open_managed_root(paths.store_root, false, seam)
	} else {
		lock_fd, lock_found = open_dir(paths.lock_root, true)
	}
	if lock_found != .Found {return "unsafe lock root"}
	defer close_fd(lock_fd)
	guard, held, problem := guard_take(paths, true, seam)
	if problem != "" {return problem}
	if !held {return "unsafe package store"}
	defer guard_release(&guard)
	if journal_pending(paths) {return "package store has an interrupted transaction"}
	current, lock_problem := read_lockfile(paths.lock_root)
	if lock_problem != "" {return lock_problem}
	if current.present != plan.before.present || string(current.bytes) != string(plan.before.bytes) {
		return "package store changed; retry"
	}

	stages := make([]string, len(plan.upserts))
	defer for stage in stages {
		if stage != "" {remove_tree(guard.store, stage)}
	}
	for u, i in plan.upserts {
		stages[i] = fmt.aprintf(".stage-%d-%d", posix.getpid(), i)
		remove_tree(guard.store, stages[i])
		if !copy_into(u.candidate.tree, guard.store, stages[i]) {return "staging the package failed"}
		staged, refused := w.services.validate(w.services.ctx, join(paths.store_root, stages[i]))
		if refused != "" {return refused}
		if staged.digest != u.candidate.digest {return "package changed while staging"}
	}

	_ = posix.mkdirat(posix.FD(guard.store), ADMISSIONS_NAME, private_mode(0o700))
	admissions := open_dir_at(guard.store, ADMISSIONS_NAME)
	if admissions < 0 {return "untrusted admission receipt"}
	defer close_fd(admissions)
	journal := "{\"state\":\"applying\"}"
	journal_result := write_atomic(guard.store, JOURNAL_NAME, transmute([]u8)journal, 0o600, seam)
	if journal_result == .Unpublished {return "writing the transaction journal failed"}
	if journal_result == .Visible {return "transaction journal publication is uncertain; recovery required"}

	undo := make([dynamic]Undo)
	apply_problem, selected := apply_plan(guard.store, admissions, lock_fd, paths, plan, stages, &undo, seam)
	if !selected {
		if !roll_back(guard.store, admissions, undo[:], seam) {return "package store recovery required"}
		if seam != nil {seam.saw_undo_journal_unlink = true}
		unlink_ok := (seam == nil || !seam.fail_undo_journal_unlink) && posix.unlinkat(posix.FD(guard.store), JOURNAL_NAME, {}) == .OK
		sync_ok := false
		if unlink_ok {
			if seam != nil {seam.saw_undo_journal_sync = true}
			sync_ok = (seam == nil || !seam.fail_undo_journal_sync) && posix.fsync(posix.FD(guard.store)) == .OK
		}
		if !unlink_ok {return "package store recovery required"}
		if !sync_ok {return "package store recovery confirmation is uncertain"}
		return apply_problem
	}
	if apply_problem != "" {return apply_problem}
	for u in undo {
		if u.had_tree && !remove_tree_checked(guard.store, backup_name(u.key)) {return "package store cleanup failed; recovery required"}
	}
	if posix.unlinkat(posix.FD(guard.store), JOURNAL_NAME, {}) != .OK {return "clearing the transaction journal failed; recovery required"}
	if seam != nil {append(&seam.events, "store:unlink")}
	if posix.fsync(posix.FD(guard.store)) != .OK {return "package store cleanup confirmation is uncertain"}
	if seam != nil {append(&seam.events, "store:sync")}
	return ""
}

@(private)
apply_plan :: proc(store_fd, admissions, lock_fd: i32, paths: Paths, plan: Plan, stages: []string, undo: ^[dynamic]Undo, seam: ^Atomic_Test_Seam) -> (string, bool) {
	entries := slice.clone_to_dynamic(plan.before.entries)
	for u, i in plan.upserts {
		key := view.installed_key(u.entry.name)
		if !set_aside(store_fd, admissions, key, undo) {return "replacing the installed package failed", false}
		if !rename_at(store_fd, stages[i], store_fd, key) {return "publishing the package failed", false}
		if seam != nil {append(&seam.events, "store:tree")}
		undo^[len(undo^) - 1].installed = true
		stages[i] = ""
		receipt := receipt_bytes(paths, u.entry, u.candidate.workflows)
		if write_atomic(admissions, fmt.aprintf("%s.json", key), receipt, 0o600) != .Confirmed {return "writing the admission receipt failed", false}
		at := -1
		for e, j in entries {
			if e.name == u.entry.name {at = j}
		}
		if at < 0 {
			append(&entries, u.entry)
		} else {
			entries[at] = u.entry
		}
	}
	if plan.removal != "" {
		key := view.installed_key(plan.removal)
		if !set_aside(store_fd, admissions, key, undo) {return "removing the installed package failed", false}
		file := fmt.aprintf("%s.json", key)
		if posix.unlinkat(posix.FD(admissions), cstr(file), {}) != .OK && c_errno()^ != ENOENT {
			return "removing the admission receipt failed", false
		}
		if posix.fsync(posix.FD(admissions)) != .OK {return "confirming receipt removal failed", false}
		#reverse for e, j in entries {
			if e.name == plan.removal {ordered_remove(&entries, j)}
		}
	}
	if posix.fsync(posix.FD(store_fd)) != .OK {return "confirming package store changes failed", false}
	if seam != nil {append(&seam.events, "store:sync")}
	if !plan.preserve_lock {
		result := write_atomic(lock_fd, LOCKFILE_NAME, lock_bytes(entries[:]), 0o644, seam)
		if result == .Unpublished {return "writing the lockfile failed", false}
		// Rename is the commit point even when its directory sync fails.
		if result == .Visible {return "lockfile publication is uncertain; recovery required", true}
	}
	return "", true
}
