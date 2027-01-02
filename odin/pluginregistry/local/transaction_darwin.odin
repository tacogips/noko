#+build darwin
// Replacement of one managed copy together with the index, recoverable through
// a durable journal. The index rename is the commit.
package pluginregistry_local

import "base:runtime"
import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import reg ".."

@(private)
JOURNAL_VERSION :: 1
@(private)
MAX_JOURNAL_BYTES :: 4096
@(private)
TREE_STAGE :: ".stage"
@(private)
TREE_BACKUP :: ".backup"
@(private)
JOURNAL_STAGE :: ".journal.stage"

// Identity of one managed directory and its manifest. file is zero for a
// directory whose removal was interrupted.
@(private)
Tree :: struct {
	present:   bool,
	dir, file: u64,
	digest:    string,
}

@(private)
Journal :: struct {
	version:        int,
	owner:          u32,
	id:             string,
	before_found:   bool,
	before_inode:   u64,
	before_digest:  string,
	after_inode:    u64,
	after_digest:   string,
	old_tree:       Tree,
	new_tree:       Tree,
	stage:          string,
	backup:         string,
	index_stage:    string,
}

@(private)
text_digest :: proc(data: []u8) -> string {
	hex: [64]u8
	return strings.clone(reg.digest_hex(data, &hex), context.temp_allocator)
}

@(private)
temp_c :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

// The managed directory name must hold only the one private manifest.
@(private)
inspect_tree :: proc(installed: i32, name: string, a: runtime.Allocator) -> (tree: Tree, status: reg.Status) {
	_, found := named_meta(installed, temp_c(name)) or_return
	if !found {return {}, .Ok}
	dir, opened := open_directory(installed, temp_c(name))
	if !opened {return {}, .Unsafe}
	defer close_fd(dir)
	meta, known := fd_meta(dir)
	if !known || !private_dir(dir) {return {}, .Unsafe}
	count, only, listed := manifest_entries(dir)
	if !listed || count > 1 || !only {return {}, .Unsafe}
	tree = {present = true, dir = meta.inode}
	if count == 0 {return tree, .Ok}
	data, file, present := read_private(dir, MANIFEST_NAME, reg.MAX_MANIFEST_BYTES, a) or_return
	defer delete(data, a)
	if !present {return {}, .Stale}
	tree.file = file.inode
	tree.digest = text_digest(data)
	return tree, .Ok
}

@(private)
same_tree :: proc(a, b: Tree) -> bool {
	return a.present == b.present && a.dir == b.dir && a.file == b.file && a.digest == b.digest
}

// The pinned directory, complete or with its manifest already removed.
@(private)
debris_of :: proc(found, pin: Tree) -> bool {
	return same_tree(found, pin) || (pin.present && found.present && found.dir == pin.dir && found.file == 0)
}

@(private)
remove_tree :: proc(installed: i32, name: string) -> bool {
	dir, opened := open_directory(installed, temp_c(name))
	if !opened {return false}
	_ = posix.unlinkat(posix.FD(dir), MANIFEST_NAME, {})
	close_fd(dir)
	return posix.unlinkat(posix.FD(installed), temp_c(name), {.REMOVEDIR}) == .OK
}

@(private)
move_child :: proc(dir: i32, from, to: string) -> bool {
	if fault_hit(.Move) {return false}
	return posix.renameat(posix.FD(dir), temp_c(from), posix.FD(dir), temp_c(to)) == .OK
}

// Writes a private directory holding exactly the given manifest bytes.
@(private)
write_tree :: proc(parent: i32, name: cstring, manifest: []u8) -> reg.Status {
	if posix.mkdirat(posix.FD(parent), name, transmute(posix.mode_t)u16(0o700)) != .OK {return .IO}
	dir, opened := open_directory(parent, name)
	if !opened {return .IO}
	defer close_fd(dir)
	if posix.fchmod(posix.FD(dir), transmute(posix.mode_t)u16(0o700)) != .OK {return .IO}
	return write_private(dir, MANIFEST_NAME, manifest)
}

// A new private file with a fixed name in a directory created by this call.
@(private)
write_private :: proc(dir: i32, name: cstring, data: []u8) -> reg.Status {
	fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .IO}
	defer close_fd(fd)
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return .IO}
	if !write_all(fd, data) || !full_sync(fd) {return .IO}
	return posix.fsync(posix.FD(dir)) == .OK ? .Ok : .IO
}

@(private)
open_installed :: proc(store: ^Store) -> (i32, reg.Status) {
	installed, missing, status := open_child(store.dir, "installed")
	if status != .Ok {return -1, status}
	if missing || !private_dir(installed) {
		close_fd(installed)
		return -1, .Unsafe
	}
	return installed, .Ok
}

@(private)
unused_name :: proc(dir: i32, prefix: string) -> (name: string, status: reg.Status) {
	for attempt in 0 ..< 64 {
		candidate := fmt.tprintf("%s.%d.%d", prefix, int(posix.getpid()), attempt)
		_, found := named_meta(dir, temp_c(candidate)) or_return
		if !found {return candidate, .Ok}
	}
	return "", .IO
}

// A generated name of this package. Journal text never becomes a path.
@(private)
generated_name :: proc(name, prefix: string) -> bool {
	if !strings.has_prefix(name, prefix) || len(name) > len(prefix) + 32 {return false}
	rest := name[len(prefix):]
	if len(rest) < 2 || rest[0] != '.' {return false}
	for c in rest {
		if c != '.' && (c < '0' || c > '9') {return false}
	}
	return true
}

// Only the canonical spelling of a complete journal is recognized.
@(private)
parse_journal :: proc(data: []u8) -> (journal: Journal, ok: bool) {
	if json.unmarshal(data, &journal, allocator = context.temp_allocator) != nil {return}
	again, err := json.marshal(journal, allocator = context.temp_allocator)
	if err != nil || !bytes.equal(again, data) {return}
	ok =
		journal.version == JOURNAL_VERSION &&
		journal.owner == owner() &&
		reg.valid_id(journal.id) &&
		generated_name(journal.stage, TREE_STAGE) &&
		generated_name(journal.backup, TREE_BACKUP) &&
		generated_name(journal.index_stage, INDEX_STAGE)
	return
}

// Brings an interrupted transaction to its complete old or new state. Anything
// that does not match the pins keeps the journal and blocks.
@(private)
recover :: proc(store: ^Store, a: runtime.Allocator) -> reg.Status {
	data, _, present, read := read_private(store.dir, JOURNAL_NAME, MAX_JOURNAL_BYTES, a)
	if read != .Ok {return .Journal}
	if !present {return .Ok}
	defer delete(data, a)
	journal, recognized := parse_journal(data)
	if !recognized {return .Journal}

	index, meta, found := read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, a) or_return
	defer delete(index, a)
	digest := found ? text_digest(index) : ""
	committed := found && meta.inode == journal.after_inode && digest == journal.after_digest
	unchanged :=
		found == journal.before_found &&
		(!found || (meta.inode == journal.before_inode && digest == journal.before_digest))
	if committed == unchanged {return .Journal}

	installed := open_installed(store) or_return
	defer close_fd(installed)
	live := inspect_tree(installed, journal.id, a) or_return
	staged := inspect_tree(installed, journal.stage, a) or_return
	backup := inspect_tree(installed, journal.backup, a) or_return
	if unchanged {
		if journal.new_tree.present && same_tree(live, journal.new_tree) {
			if staged.present || !move_child(installed, journal.id, journal.stage) {return .Journal}
			staged, live = live, {}
		}
		if journal.old_tree.present && !live.present && same_tree(backup, journal.old_tree) {
			if !move_child(installed, journal.backup, journal.id) {return .Journal}
			live, backup = backup, {}
		}
		if !same_tree(live, journal.old_tree) || backup.present {return .Journal}
		if staged.present {
			if !debris_of(staged, journal.new_tree) || !remove_tree(installed, journal.stage) {return .Journal}
		}
		left, exists := named_meta(store.dir, temp_c(journal.index_stage)) or_return
		if exists {
			if left.inode != journal.after_inode {return .Journal}
			if posix.unlinkat(posix.FD(store.dir), temp_c(journal.index_stage), {}) != .OK {return .IO}
		}
	} else {
		if !same_tree(live, journal.new_tree) || staged.present {return .Journal}
		if backup.present {
			if !debris_of(backup, journal.old_tree) || !remove_tree(installed, journal.backup) {return .Journal}
		}
	}
	if posix.fsync(posix.FD(installed)) != .OK {return .IO}
	if posix.unlinkat(posix.FD(store.dir), JOURNAL_NAME, {}) != .OK {return .IO}
	return posix.fsync(posix.FD(store.dir)) == .OK ? .Ok : .IO
}

// Publishes data as the index while installed/id changes to the given manifest,
// or disappears when manifest is nil. expected is the managed copy that was
// verified, absent for a new ID. The caller holds the exclusive lock.
@(private)
replace_copy :: proc(
	store: ^Store,
	index: Index,
	data: []u8,
	adm: ^Admission,
	id: string,
	expected: Tree,
	manifest: []u8,
) -> reg.Status {
	a := adm.allocator
	installed := open_installed(store) or_return
	defer close_fd(installed)
	journal := Journal {
		version = JOURNAL_VERSION,
		owner   = owner(),
		id      = id,
	}
	journal.old_tree = inspect_tree(installed, id, a) or_return
	// A stray or changed directory is never adopted or replaced.
	if !same_tree(journal.old_tree, expected) {return .Stale}
	journal.stage = unused_name(installed, TREE_STAGE) or_return
	journal.backup = unused_name(installed, TREE_BACKUP) or_return
	if index.found {
		journal.before_found = true
		journal.before_inode = index.meta.inode
		journal.before_digest = text_digest(index.data)
	}

	staged: Staged
	journaled := false
	// Before the journal exists only scratch of this call can be left.
	defer if !journaled {
		if manifest != nil {_ = remove_tree(installed, journal.stage)}
		if staged.name.n > 0 {_ = posix.unlinkat(posix.FD(store.dir), cstring(&staged.name.buf[0]), {})}
	}
	if manifest != nil {
		write_tree(installed, temp_c(journal.stage), manifest) or_return
		// The copy verifies on its own, without the original.
		journal.new_tree = inspect_tree(installed, journal.stage, a) or_return
		if journal.new_tree.digest != text_digest(manifest) {return .Stale}
		if posix.fsync(posix.FD(installed)) != .OK {return .IO}
	}
	staged = stage_file(store.dir, INDEX_STAGE, data) or_return
	journal.after_inode = staged.meta.inode
	journal.after_digest = text_digest(data)
	journal.index_stage = string(staged.name.buf[:staged.name.n])

	encoded, encode_error := json.marshal(journal, allocator = context.temp_allocator)
	if encode_error != nil {return .Memory}
	record := stage_file(store.dir, JOURNAL_STAGE, encoded) or_return
	if posix.renameat(posix.FD(store.dir), cstring(&record.name.buf[0]), posix.FD(store.dir), JOURNAL_NAME) != .OK {
		_ = posix.unlinkat(posix.FD(store.dir), cstring(&record.name.buf[0]), {})
		return .IO
	}
	journaled = true
	adm.journaled = true

	status := swap_trees(store, index, &staged, data, adm, installed, journal)
	if status == .Uncertain {return status}
	// Recovery either restores the old state or finishes the committed one.
	if recover(store, a) != .Ok {return .Uncertain}
	return status
}

// An interruption or unknown outcome is Uncertain and keeps the journal.
@(private)
swap_trees :: proc(
	store: ^Store,
	index: Index,
	staged: ^Staged,
	data: []u8,
	adm: ^Admission,
	installed: i32,
	journal: Journal,
) -> reg.Status {
	if posix.fsync(posix.FD(store.dir)) != .OK {return .IO}
	if fault_hit(.Stop_Journaled) {return .Uncertain}
	run_commit_hook()
	revalidate(store, index, adm) or_return
	old := inspect_tree(installed, journal.id, adm.allocator) or_return
	if !same_tree(old, journal.old_tree) {return .Stale}
	if journal.old_tree.present && !move_child(installed, journal.id, journal.backup) {return .IO}
	if fault_hit(.Stop_Old_Moved) {return .Uncertain}
	if journal.new_tree.present && !move_child(installed, journal.stage, journal.id) {return .IO}
	if fault_hit(.Stop_New_Placed) {return .Uncertain}
	if posix.fsync(posix.FD(installed)) != .OK {return .IO}
	live := inspect_tree(installed, journal.id, adm.allocator) or_return
	if !same_tree(live, journal.new_tree) {return .Stale}
	revalidate(store, index, adm) or_return
	commit_index(store, index, staged, data, adm.allocator) or_return
	return fault_hit(.Stop_Committed) ? .Uncertain : .Ok
}
