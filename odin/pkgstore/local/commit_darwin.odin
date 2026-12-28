#+build darwin
// The store guard and the one transaction that changes trees, receipts and the
// lockfile. The lockfile rename is the commit point. Every name, identity and
// document is prepared before the journal, and nothing is removed or replaced
// unless it is the object that preparation saw.
package pkgstore_local

import "core:encoding/json"
import "core:fmt"
import "core:sys/posix"
import store "../../pkgstore"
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

// Take the store guard. Only an exclusive guard may create the store, and it
// confirms the entries of .noko and packages first. A shared guard creates nothing.
@(private)
guard_take :: proc(paths: Paths, exclusive: bool, w: ^Work = nil) -> (Guard, bool, string) {
	return guard_open(paths, exclusive, exclusive, w)
}

@(private)
guard_open :: proc(paths: Paths, exclusive, create: bool, w: ^Work = nil) -> (g: Guard, present: bool, err: string) {
	g = {-1, -1}
	fd: i32
	found: Stat_Result
	if create {
		fd, found = open_confirmed(w, paths.store_root, 2)
	} else {
		fd, found = open_dir(paths.store_root)
	}
	if found == .Absent {return g, false, ""}
	if found != .Found {return g, false, "unsafe package store"}
	g.store = fd
	flags: posix.O_Flags = {.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if create {flags += {.CREAT, .RDWR}}
	b: Path_Buffer
	g.file = i32(posix.openat(posix.FD(g.store), cstr(GUARD_NAME, &b), flags, private_mode(0o600)))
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
Upsert_Action :: enum {Refuse, Create, Replace}

@(private)
Upsert :: struct {
	candidate: Candidate,
	entry:     Entry,
	action:    Upsert_Action,
}

@(private)
Plan :: struct {
	before:        Lockfile,
	upserts:       []Upsert,
	removal:       string, // "" removes nothing
	preserve_lock: bool,
}

// One package of a transaction: what was there, the private names used for it
// and which effects have completed. Upserts come first, in plan order.
@(private)
Change :: struct {
	name, key, file:             string, // file is the receipt
	stage, backup, trash:        string, // in the store
	receipt_backup, receipt_trash: string, // in the admissions directory
	had_tree, had_receipt:       bool,
	tree_id, receipt_id:         Identity, // of the previous objects
	stage_id, published_id:      Identity, // of the new tree and receipt
	receipt:                     []u8, // the new receipt
	prior_receipt_digest:        string,
	staged:                      bool, // an owned stage directory exists
	tree_moved, receipt_moved:   bool,
	tree_published:              bool,
	receipt_published:           bool,
}

// Storage belongs to the command arena and is allocated before any effect.
@(private)
transaction_storage :: proc(upserts: int, removal: bool) -> ([]Change, bool) {
	if upserts < 0 || (removal && upserts == max(int)) {return nil, false}
	changes, err := make([]Change, upserts + (1 if removal else 0))
	if err != nil {return nil, false}
	return changes, true
}

@(private)
absent_at :: proc(dir: i32, name: string) -> bool {
	_, found := stat_at(dir, name)
	return found == .Absent
}

// The admissions directory as preflight saw it. A handle to a directory that
// was renamed away still works, so every use first asks the live store.
@(private)
Admissions :: struct {
	fd: i32, // -1 while the directory does not exist
	id: Identity,
}

@(private)
LOCK_TRANSFER :: -1 // the file step index of the lockfile
@(private)
JOURNAL_TRANSFER :: -2 // the file step index of the journal

@(private)
DETACHED :: "admission receipt directory changed; recovery required"

@(private)
admissions_bound :: proc(store_fd: i32, a: Admissions) -> bool {
	if a.fd < 0 {return false}
	m, found := stat_at(store_fd, ADMISSIONS_NAME)
	return found == .Found && is_dir(m) && m.id == a.id
}

// What a transfer of a transaction requires, checked next to its rename. A
// separate stat cannot make the rename atomic with that check.
// lifetime: admissions.fd is borrowed from the transaction for one transfer.
@(private)
Binding :: struct {
	store:      i32,
	admissions: Admissions,
	lost:       bool, // latched: a transfer was blocked
}

@(private)
binding_holds :: proc(b: ^Binding) -> bool {
	if !admissions_bound(b.store, b.admissions) {b.lost = true}
	return !b.lost
}

// Open the live admissions directory and record which directory it is.
@(private)
admissions_open :: proc(store_fd: i32) -> (a: Admissions, ok: bool) {
	a.fd = open_dir_at(store_fd, ADMISSIONS_NAME)
	if a.fd < 0 {return a, c_errno()^ == ENOENT}
	id, known := identity_of(a.fd)
	a.id = id
	if !known || !admissions_bound(store_fd, a) {
		close_fd(a.fd)
		return {-1, {}}, false
	}
	return a, true
}

// Name one package and record what occupies it. False refuses the destination.
// admissions is -1 while the directory does not exist.
@(private)
prepare_change :: proc(store_fd, admissions: i32, name: string, index: int, c: ^Change) -> bool {
	pid := posix.getpid()
	c.name = name
	c.key = view.installed_key(name)
	if c.key == "" {return false}
	c.file = fmt.aprintf("%s.json", c.key)
	c.stage = fmt.aprintf(".stage-%d-%d", pid, index)
	c.backup = fmt.aprintf(".old-%s", c.key)
	c.trash = fmt.aprintf(".trash-%d-%d", pid, index)
	c.receipt_backup = fmt.aprintf(".old-%s", c.file)
	c.receipt_trash = fmt.aprintf(".trash-%d-%s", pid, c.file)
	if c.file == "" || c.stage == "" || c.backup == "" || c.trash == "" || c.receipt_backup == "" || c.receipt_trash == "" {return false}
	if !absent_at(store_fd, c.backup) || !absent_at(store_fd, c.trash) {return false}
	tree, tree_found := stat_at(store_fd, c.key)
	if tree_found == .Failed || (tree_found == .Found && !is_dir(tree)) {return false}
	c.had_tree, c.tree_id = tree_found == .Found, tree.id
	if admissions < 0 {return true}
	if !absent_at(admissions, c.receipt_backup) || !absent_at(admissions, c.receipt_trash) {return false}
	receipt, receipt_found := stat_at(admissions, c.file)
	if receipt_found == .Failed || (receipt_found == .Found && (!is_reg(receipt) || receipt.links != 1)) {return false}
	c.had_receipt, c.receipt_id = receipt_found == .Found, receipt.id
	return true
}

@(private)
receipt_limit :: proc(w: ^Work) -> int {
	return w.receipt_limit if w.receipt_limit > 0 else DOCUMENT_LIMIT
}

// Fill every slot and refuse every unauthorized destination before any effect.
@(private)
prepare_changes :: proc(w: ^Work, store_fd, admissions: i32, paths: Paths, plan: Plan, changes: []Change) -> string {
	occupied := "package destination is already occupied"
	for &c, i in changes {
		if !proceed(w, .Prepare, i) {return "preparing the transaction failed"}
		upsert := i < len(plan.upserts)
		name := plan.upserts[i].entry.name if upsert else plan.removal
		if !prepare_change(store_fd, admissions, name, i, &c) {return occupied if complete(w) else OUT_OF_MEMORY}
		for previous in changes[:i] {
			if previous.key == c.key {return occupied}
		}
		_, registered := find_entry(plan.before, name)
		if upsert {
			u := plan.upserts[i]
			switch u.action {
			case .Create:
				if registered || c.had_tree || c.had_receipt {return occupied}
			case .Replace:
				if !registered {return occupied}
			case .Refuse:
				return occupied
			}
			if !absent_at(store_fd, c.stage) {return "staging the package failed"}
			c.receipt = receipt_bytes(paths, u.entry, u.candidate.workflows)
			// The reader of receipts refuses more than this.
			if !complete(w) {return OUT_OF_MEMORY}
			if len(c.receipt) == 0 || len(c.receipt) > receipt_limit(w) {return "writing the admission receipt failed"}
		} else if !registered {
			return occupied
		}
		if c.had_receipt {
			data, found := read_at(admissions, c.file)
			if found != .Found {return "untrusted admission receipt"}
			c.prior_receipt_digest = hex_sha256(data)
		}
	}
	return ""
}

// The lockfile entries after the plan.
@(private)
next_entries :: proc(plan: Plan) -> ([]Entry, bool) {
	out, err := make([dynamic]Entry, 0, len(plan.before.entries) + len(plan.upserts))
	if err != nil {return nil, false}
	for e in plan.before.entries {
		if e.name != plan.removal {append(&out, e)}
	}
	for u in plan.upserts {
		at := -1
		for e, i in out {
			if e.name == u.entry.name {at = i}
		}
		if at < 0 {
			append(&out, u.entry)
		} else {
			out[at] = u.entry
		}
	}
	// safety: out lives in the command arena and is never deleted on its own.
	return out[:], true
}

// The durable record of a transaction: with the backups it names, it holds what
// recovery needs after this command's memory is gone.
@(private)
journal_bytes :: proc(plan: Plan, changes: []Change, next_lock: []u8) -> []u8 {
	list := make(json.Array)
	for c in changes {
		item := make(json.Object)
		item["key"] = json.String(c.key)
		item["backup"] = json.String(c.backup)
		item["receiptBackup"] = json.String(c.receipt_backup)
		item["hadTree"] = json.Boolean(c.had_tree)
		item["treeDevice"] = json.Integer(i64(c.tree_id.device))
		item["treeInode"] = json.Integer(i64(c.tree_id.inode))
		item["priorReceipt"] = json.String(c.prior_receipt_digest)
		append(&list, item)
	}
	root := make(json.Object)
	root["state"] = json.String("applying")
	root["oldLock"] = json.String(hex_sha256(plan.before.bytes))
	root["newLock"] = json.String(hex_sha256(next_lock))
	root["changes"] = list
	text := canonical(root)
	return transmute([]u8)text
}

// Whether name still is the saved receipt: the same object with the same bytes.
@(private)
receipt_is :: proc(dir: i32, name: string, c: Change) -> bool {
	m, found := stat_at(dir, name)
	if found != .Found || m.id != c.receipt_id {return false}
	data, read := read_at(dir, name)
	return read == .Found && hex_sha256(data) == c.prior_receipt_digest
}

// Remove the published receipt and return the saved one. A backup that is not
// the saved receipt is never promoted.
@(private)
restore_receipt :: proc(w: ^Work, store_fd: i32, admissions: Admissions, c: Change, index: int) -> bool {
	if c.receipt_published && !(admissions_bound(store_fd, admissions) && remove_owned(admissions.fd, c.file, c.published_id, c.receipt_trash)) {return false}
	if !c.receipt_moved {return true}
	return proceed(w, .Restore_Receipt, index) && admissions_bound(store_fd, admissions) &&
	       receipt_is(admissions.fd, c.receipt_backup, c) &&
	       move_owned(admissions.fd, c.receipt_backup, c.file, c.receipt_id, .Restore) == .Moved
}

@(private)
restore_tree :: proc(w: ^Work, store_fd: i32, c: Change, index: int) -> bool {
	if c.tree_published && !remove_owned(store_fd, c.key, c.stage_id, c.trash) {return false}
	if !c.tree_moved {return true}
	if !proceed(w, .Restore, index) {return false}
	m, found := stat_at(store_fd, c.backup)
	if found != .Found || m.id != c.tree_id {return false}
	return move_owned(store_fd, c.backup, c.key, c.tree_id, .Restore) == .Moved
}

// Every reverted effect left the previous object, or the previous absence.
@(private)
reverted :: proc(store_fd, admissions: i32, c: Change) -> bool {
	if c.tree_moved {
		m, found := stat_at(store_fd, c.key)
		if found != .Found || m.id != c.tree_id {return false}
	} else if c.tree_published && !absent_at(store_fd, c.key) {
		return false
	}
	if c.receipt_moved {return receipt_is(admissions, c.file, c)}
	return !c.receipt_published || absent_at(admissions, c.file)
}

// Undo completed effects in reverse order. The receipt and the tree of one
// package are independent: both are attempted. After a package that cannot be
// restored, the rest is left for recovery. A detached admissions directory is
// never restored into. True only when every reverted effect was confirmed.
@(private)
roll_back :: proc(w: ^Work, store_fd: i32, admissions: Admissions, changes: []Change) -> bool {
	if !admissions_bound(store_fd, admissions) {return false}
	#reverse for c, i in changes {
		receipt := restore_receipt(w, store_fd, admissions, c, i)
		tree := restore_tree(w, store_fd, c, i)
		if !receipt || !tree {return false}
	}
	if !proceed(w, .Rollback_Sync) || posix.fsync(posix.FD(store_fd)) != .OK || posix.fsync(posix.FD(admissions.fd)) != .OK {return false}
	for c in changes {
		if !reverted(store_fd, admissions.fd, c) {return false}
	}
	return admissions_bound(store_fd, admissions)
}

// Clear the journal after the store reached a durable state. If the removal
// cannot be made durable, a blocker is written again.
@(private)
clear_journal :: proc(w: ^Work, store_fd: i32, admissions: Admissions) -> string {
	b: Path_Buffer
	if !proceed(w, .Journal_Unlink) {return "clearing the transaction journal failed; recovery required"}
	if !admissions_bound(store_fd, admissions) {return DETACHED}
	if posix.unlinkat(posix.FD(store_fd), cstr(JOURNAL_NAME, &b), {}) != .OK {
		return "clearing the transaction journal failed; recovery required"
	}
	if !proceed(w, .Journal_Sync) || posix.fsync(posix.FD(store_fd)) != .OK {
		blocker := "{\"state\":\"uncertain\"}"
		_ = write_atomic(store_fd, JOURNAL_NAME, transmute([]u8)blocker, 0o600)
		return "journal removal is uncertain; recovery required"
	}
	return ""
}

// Apply prepared effects after journaling. It builds no name or document. Only
// a verified move sets a completed flag; an unresolved one keeps the journal.
@(private)
apply_changes :: proc(w: ^Work, store_fd: i32, admissions: Admissions, lock_fd: i32, plan: Plan, changes: []Change, next_lock: []u8) -> (problem: string, finish: store.Finish) {
	for &c, i in changes {
		upsert := i < len(plan.upserts)
		if c.had_tree {
			switch move_owned(store_fd, c.key, c.backup, c.tree_id, .Set_Aside, w, .Inspect_Tree, .Reverse_Tree, i) {
			case .Moved: c.tree_moved = true
			case .None: return "replacing the installed package failed" if upsert else "removing the installed package failed", .Undo
			case .Unresolved, .Stranded: return "moving the installed package aside is uncertain; recovery required", .Keep_Pending
			}
		}
		if upsert {
			if !proceed(w, .Publish_Stage, i) {return "publishing the package failed", .Undo}
			// Only the validated stage directory is accepted under the public name.
			switch move_owned(store_fd, c.stage, c.key, c.stage_id, .Transfer) {
			case .Moved:
				c.tree_published, c.staged = true, false
				_ = proceed(w, .Tree_Published, i)
			case .None: return "publishing the package failed", .Undo
			case .Unresolved, .Stranded: return "publishing the package is uncertain; recovery required", .Keep_Pending
			}
		}
		if c.had_receipt {
			if !admissions_bound(store_fd, admissions) {return DETACHED, .Keep_Pending}
			switch move_owned(admissions.fd, c.file, c.receipt_backup, c.receipt_id, .Set_Aside, w, .Inspect_Receipt, .Reverse_Receipt, i) {
			case .Moved: c.receipt_moved = true
			case .None: return "writing the admission receipt failed" if upsert else "removing the admission receipt failed", .Undo
			case .Unresolved, .Stranded: return "moving the admission receipt aside is uncertain; recovery required", .Keep_Pending
			}
		}
		if upsert {
			if !proceed(w, .Publish_Receipt, i) {return "writing the admission receipt failed", .Undo}
			if !admissions_bound(store_fd, admissions) {return DETACHED, .Keep_Pending}
			binding := Binding{store = store_fd, admissions = admissions}
			publication, id := write_atomic_publication(admissions.fd, c.file, c.receipt, 0o600, true, w, i, &binding)
			c.receipt_published, c.published_id = publication != .Unpublished, id
			if binding.lost {return DETACHED, .Keep_Pending}
			if publication != .Durable {return "writing the admission receipt failed", .Undo}
		}
	}
	if !sync_step(w, store_fd, .Store_Sync, 0) || !sync_step(w, admissions.fd, .Store_Sync, 1) {
		return "syncing the package store failed", .Undo
	}
	if !admissions_bound(store_fd, admissions) {return DETACHED, .Keep_Pending}
	if release_problem := release_current(w); release_problem != "" {return release_problem, .Undo}
	if plan.preserve_lock {return "", .Complete}
	publication := Publication.Unpublished
	rename := proceed(w, .Lock_Rename)
	if release_problem := release_current(w); release_problem != "" {return release_problem, .Undo}
	if !admissions_bound(store_fd, admissions) {return DETACHED, .Keep_Pending}
	if rename {
		binding := Binding{store = store_fd, admissions = admissions}
		publication, _ = write_atomic_publication(lock_fd, LOCKFILE_NAME, next_lock, 0o644, false, w, LOCK_TRANSFER, &binding, .Lock_Sync)
		if binding.lost {return DETACHED, .Keep_Pending}
	}
	switch store.publication_finish(publication) {
	case .Undo: return "writing the lockfile failed", .Undo
	case .Keep_Pending: return "lockfile publication is uncertain; recovery required", .Keep_Pending
	case .Complete:
	}
	return "", .Complete
}

// Stage and re-admit every new tree.
@(private)
stage_changes :: proc(w: ^Work, store_fd: i32, paths: Paths, plan: Plan, changes: []Change) -> string {
	for u, i in plan.upserts {
		c := &changes[i]
		if !proceed(w, .Stage_Create, i) {return "staging the package failed"}
		path := join(paths.store_root, c.stage)
		if path == "" {return OUT_OF_MEMORY}
		id, created, copied := copy_into(w, u.candidate.tree, store_fd, c.stage, path)
		c.staged, c.stage_id = created, id
		if !copied {return "staging the package failed"}
		staged, refused := w.services.validate(w.services.ctx, path)
		if refused != "" {return refused}
		if staged.digest != u.candidate.digest {return "package changed while staging"}
	}
	return ""
}

// Apply a plan under the exclusive guard. Any failure before the commit point
// restores the previous trees and receipts and leaves the lockfile alone.
@(private)
commit :: proc(w: ^Work, paths: Paths, plan: Plan) -> string {
	if !complete(w) {return OUT_OF_MEMORY}
	// The user lock root is the managed .noko itself; a project root is the cwd.
	lock_fd, lock_found := open_confirmed(w, paths.lock_root, 1 if paths.scope == SCOPE_USER else 0)
	if lock_found != .Found {return "unsafe lock root"}
	defer close_fd(lock_fd)
	guard, held, problem := guard_take(paths, true, w)
	if problem != "" {return problem}
	if !held {return "unsafe package store"}
	defer guard_release(&guard)
	if journal_pending(paths) {return "package store has an interrupted transaction"}
	if changed := lock_unchanged(paths, plan.before); changed != "" {return changed}

	changes, allocated := transaction_storage(len(plan.upserts), plan.removal != "")
	if !allocated {return "allocating transaction storage failed"}
	admissions, trusted := admissions_open(guard.store)
	if !trusted {return "untrusted admission receipt"}
	defer close_fd(admissions.fd)
	if refused := prepare_changes(w, guard.store, admissions.fd, paths, plan, changes); refused != "" {return refused}
	next_lock := plan.before.bytes
	if !plan.preserve_lock {
		entries, listed := next_entries(plan)
		if !listed {return OUT_OF_MEMORY}
		next_lock = lock_bytes(entries)
		if next_lock == nil || len(next_lock) > DOCUMENT_LIMIT {return "writing the lockfile failed"}
	}
	journal := journal_bytes(plan, changes, next_lock)
	if !complete(w) {return OUT_OF_MEMORY}

	// Only stage directories this command created are removed.
	defer for c in changes {
		if c.staged {_ = remove_owned(guard.store, c.stage, c.stage_id, c.trash)}
	}
	if refused := stage_changes(w, guard.store, paths, plan, changes); refused != "" {return refused}
	if !complete(w) {return OUT_OF_MEMORY}

	if admissions.fd < 0 {
		// The preflight saw no directory, so one that exists now is not ours.
		b: Path_Buffer
		if posix.mkdirat(posix.FD(guard.store), cstr(ADMISSIONS_NAME, &b), private_mode(0o700)) != .OK {return "untrusted admission receipt"}
		opened: bool
		admissions, opened = admissions_open(guard.store)
		if !opened || admissions.fd < 0 {return "untrusted admission receipt"}
	}
	if !admissions_bound(guard.store, admissions) {return "admission receipt directory changed"}
	if !proceed(w, .Journal_Write) {return "writing the transaction journal failed"}
	if release_problem := release_current(w); release_problem != "" {return release_problem}
	if !admissions_bound(guard.store, admissions) {return "admission receipt directory changed"}
	// Nothing is applied without a durable journal. A visible one stays and
	// blocks the next writer.
	marked, _ := write_atomic_publication(guard.store, JOURNAL_NAME, journal, 0o600, true, w, JOURNAL_TRANSFER)
	switch marked {
	case .Unpublished: return "writing the transaction journal failed"
	case .Visible:
		w.recovery = true
		return "transaction journal publication is uncertain; recovery required"
	case .Durable:
	}
	// The journal stands until a verified cleanup removes it.
	w.recovery = true

	failure, finish := apply_changes(w, guard.store, admissions, lock_fd, plan, changes, next_lock)
	switch finish {
	case .Undo:
		if !roll_back(w, guard.store, admissions, changes) {return "package store rollback is uncertain; recovery required"}
		if uncertain := clear_journal(w, guard.store, admissions); uncertain != "" {return uncertain}
		w.recovery = false
		return failure
	case .Keep_Pending:
		return failure
	case .Complete:
	}
	w.committed = true
	for c, i in changes {
		if (c.tree_moved || c.receipt_moved) && !proceed(w, .Remove_Backup, i) {return "cleaning transaction backup failed; recovery required"}
		if !admissions_bound(guard.store, admissions) {return DETACHED}
		if c.tree_moved && !remove_owned(guard.store, c.backup, c.tree_id, c.trash) {return "cleaning transaction backup failed; recovery required"}
		if c.receipt_moved && !remove_owned(admissions.fd, c.receipt_backup, c.receipt_id, c.receipt_trash) {return "cleaning transaction backup failed; recovery required"}
	}
	if posix.fsync(posix.FD(guard.store)) != .OK || posix.fsync(posix.FD(admissions.fd)) != .OK {
		return "cleaning transaction backup failed; recovery required"
	}
	if uncertain := clear_journal(w, guard.store, admissions); uncertain != "" {return uncertain}
	w.recovery = false
	return ""
}
