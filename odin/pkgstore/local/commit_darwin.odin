#+build darwin
// The store guard and the one transaction that changes trees, receipts and the
// lockfile. The lockfile rename is the commit point.
package pkgstore_local

import "core:fmt"
import "core:slice"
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
guard_take :: proc(paths: Paths, exclusive: bool) -> (g: Guard, present: bool, err: string) {
	g = {-1, -1}
	fd, found := open_dir(paths.store_root, exclusive)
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
	installed:      bool,
	receipt:        []u8,
	had_receipt:    bool,
}

@(private)
backup_name :: proc(key: string) -> string {
	return fmt.aprintf(".old-%s", key)
}

@(private)
roll_back :: proc(store_fd, admissions: i32, undo: []Undo) {
	#reverse for u in undo {
		file := fmt.aprintf("%s.json", u.key)
		if u.installed {remove_tree(store_fd, u.key)}
		if u.had_tree {_ = rename_at(store_fd, backup_name(u.key), store_fd, u.key)}
		if u.had_receipt {
			_ = write_atomic(admissions, file, u.receipt, 0o600)
		} else {
			_ = posix.unlinkat(posix.FD(admissions), cstr(file), {})
		}
	}
}

// Move one installed tree and receipt aside and remember how to restore them.
@(private)
set_aside :: proc(store_fd, admissions: i32, key: string, undo: ^[dynamic]Undo) -> bool {
	u := Undo{key = key}
	data, result := read_at(admissions, fmt.aprintf("%s.json", key))
	if result == .Failed {return false}
	u.receipt, u.had_receipt = data, result == .Found
	_, tree := stat_at(store_fd, key)
	if tree == .Failed {return false}
	if tree == .Found {
		remove_tree(store_fd, backup_name(key))
		if !rename_at(store_fd, key, store_fd, backup_name(key)) {return false}
		u.had_tree = true
	}
	append(undo, u)
	return true
}

// Apply a plan under the exclusive guard. Any failure before the commit point
// restores the previous trees and receipts and leaves the lockfile alone.
@(private)
commit :: proc(w: ^Work, paths: Paths, plan: Plan) -> string {
	lock_fd, lock_found := open_dir(paths.lock_root, true)
	if lock_found != .Found {return "unsafe lock root"}
	defer close_fd(lock_fd)
	guard, held, problem := guard_take(paths, true)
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
	if !write_atomic(guard.store, JOURNAL_NAME, transmute([]u8)journal, 0o600) {return "writing the transaction journal failed"}

	undo := make([dynamic]Undo)
	applied := false
	defer if !applied {
		roll_back(guard.store, admissions, undo[:])
		_ = posix.unlinkat(posix.FD(guard.store), JOURNAL_NAME, {})
	}
	entries := slice.clone_to_dynamic(plan.before.entries)
	for u, i in plan.upserts {
		key := view.installed_key(u.entry.name)
		if !set_aside(guard.store, admissions, key, &undo) {return "replacing the installed package failed"}
		if !rename_at(guard.store, stages[i], guard.store, key) {return "publishing the package failed"}
		undo[len(undo) - 1].installed = true
		stages[i] = ""
		receipt := receipt_bytes(paths, u.entry, u.candidate.workflows)
		if !write_atomic(admissions, fmt.aprintf("%s.json", key), receipt, 0o600) {return "writing the admission receipt failed"}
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
		if !set_aside(guard.store, admissions, key, &undo) {return "removing the installed package failed"}
		file := fmt.aprintf("%s.json", key)
		if posix.unlinkat(posix.FD(admissions), cstr(file), {}) != .OK && c_errno()^ != ENOENT {
			return "removing the admission receipt failed"
		}
		#reverse for e, j in entries {
			if e.name == plan.removal {ordered_remove(&entries, j)}
		}
	}
	if !plan.preserve_lock && !write_atomic(lock_fd, LOCKFILE_NAME, lock_bytes(entries[:]), 0o644) {
		return "writing the lockfile failed"
	}
	applied = true
	for u in undo {
		if u.had_tree {remove_tree(guard.store, backup_name(u.key))}
	}
	if posix.unlinkat(posix.FD(guard.store), JOURNAL_NAME, {}) != .OK {return "clearing the transaction journal failed"}
	return ""
}
