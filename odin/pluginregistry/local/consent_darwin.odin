#+build darwin
// Config directory discovery and the installation evidence behind release
// approval. Evidence is borrowed and valid only while its locks are held.
// Contract: docs/migration/noko-durable-local-plugin-config.md
package pluginregistry_local

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import reg ".."

foreign import plc_libc "system:c"

@(default_calling_convention = "c")
foreign plc_libc {
	@(private, link_name = "renameatx_np")
	plc_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
CONFIG_DIR_NAME: cstring = "config"
@(private)
INSTALLED_DIR_NAME: cstring = "installed"
@(private)
VERIFIED_DIR_NAME: cstring = "verified-releases"
@(private)
TRANSACTION_LOCK_NAME: cstring = ".release-transaction.lock"
@(private)
MAX_VERIFIED_BYTES :: 1024 * 1024
@(private, rodata)
STORE_CHILDREN := [?]cstring{"installed", "config", "state", "logs"}

@(private)
store_root :: proc(base: string, root: ^Path) -> reg.Status {
	if base == "" {return .Invalid_Directory}
	resolved: Path
	resolve_dir(base, &resolved) or_return
	root.n = 0
	text := path_text(&resolved)
	if text != "/" && !path_add(root, text) {return .Invalid_Directory}
	return path_add(root, STORE_SUFFIX) ? .Ok : .Invalid_Directory
}

@(private)
make_private_child :: proc(dir: i32, name: cstring) -> reg.Status {
	child, missing := open_child(dir, name) or_return
	if missing {return .Stale}
	defer close_fd(child)
	if posix.fchmod(posix.FD(child), transmute(posix.mode_t)u16(0o700)) != .OK {return .IO}
	return private_dir(child) ? .Ok : .Unsafe
}

// Remove only what fill_stage can have created.
@(private)
discard_stage :: proc(parent: i32, stage: cstring) {
	child, missing, status := open_child(parent, stage)
	if missing || status != .Ok {return}
	_ = posix.unlinkat(posix.FD(child), LOCK_NAME, {})
	for name in STORE_CHILDREN {_ = posix.unlinkat(posix.FD(child), name, {.REMOVEDIR})}
	close_fd(child)
	_ = posix.unlinkat(posix.FD(parent), stage, {.REMOVEDIR})
}

@(private)
fill_stage :: proc(parent: i32, stage: cstring) -> reg.Status {
	make_private_child(parent, stage) or_return
	child, missing := open_child(parent, stage) or_return
	if missing {return .Stale}
	defer close_fd(child)
	for name in STORE_CHILDREN {
		if posix.mkdirat(posix.FD(child), name, transmute(posix.mode_t)u16(0o700)) != .OK {return .IO}
		make_private_child(child, name) or_return
	}
	lock := i32(posix.openat(posix.FD(child), LOCK_NAME, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if lock < 0 {return .IO}
	defer close_fd(lock)
	if posix.fchmod(posix.FD(lock), transmute(posix.mode_t)u16(0o600)) != .OK {return .IO}
	if _, private := private_file(lock); !private {return .Unsafe}
	if posix.fsync(posix.FD(lock)) != .OK || posix.fsync(posix.FD(child)) != .OK {return .IO}
	return .Ok
}

// Publish a complete empty store by one exclusive rename. A concurrent winner
// is left alone and reopened by the caller.
@(private)
initialize_store :: proc(base: ^Path) -> reg.Status {
	top, missing := walk(path_text(base)) or_return
	if missing {return .Invalid_Directory}
	defer close_fd(top)
	if posix.mkdirat(posix.FD(top), ".noko", transmute(posix.mode_t)u16(0o700)) != .OK && plr_errno()^ != EEXIST {
		return .IO
	}
	parent, absent := open_child(top, ".noko") or_return
	if absent {return .Stale}
	defer close_fd(parent)
	if !safe_ancestor(parent) {return .Unsafe}
	stage: Path
	made := false
	for attempt in 0 ..< 64 {
		stage = {}
		stage.n = len(fmt.bprintf(stage.buf[:PATH_CAP], ".plugins.stage.%d.%d", int(posix.getpid()), attempt))
		if posix.mkdirat(posix.FD(parent), cstring(&stage.buf[0]), transmute(posix.mode_t)u16(0o700)) == .OK {
			made = true
			break
		}
		if plr_errno()^ != EEXIST {return .IO}
	}
	if !made {return .IO}
	name := cstring(&stage.buf[0])
	published := false
	defer if !published {discard_stage(parent, name)}
	fill_stage(parent, name) or_return
	if plc_renameatx(parent, name, parent, "plugins", RENAME_EXCL) != 0 {
		return plr_errno()^ == EEXIST ? .Ok : .IO
	}
	published = true
	return posix.fsync(posix.FD(parent)) == .OK ? .Ok : .Uncertain
}

// The config directory of one plugin below base, which is HOME or the working
// directory. Only an absent store is initialized. The leaf is checked and never
// created. The caller owns the returned path.
config_dir :: proc(base, id: string, allocator: runtime.Allocator) -> (path: string, status: reg.Status) {
	if !reg.valid_id(id) {return "", .Invalid_ID}
	root: Path
	store_root(base, &root) or_return
	store: Store
	present := open_store(&store, &root, false) or_return
	if !present {
		resolved: Path
		resolve_dir(base, &resolved) or_return
		initialize_store(&resolved) or_return
		present = open_store(&store, &root, false) or_return
		if !present {return "", .Stale}
	}
	defer close_store(&store)
	config, absent := open_child(store.dir, CONFIG_DIR_NAME) or_return
	if absent {return "", .Unsafe}
	defer close_fd(config)
	name: Path
	if !path_add(&name, id) {return "", .Invalid_ID}
	leaf, no_leaf := open_child(config, cstring(&name.buf[0])) or_return
	if !no_leaf {
		ok := private_dir(leaf)
		close_fd(leaf)
		if !ok {return "", .Unsafe}
	}
	check_current(&store) or_return
	out, err := strings.concatenate({path_text(&root), "/config/", id}, allocator)
	if err != nil {return "", .Memory}
	return out, .Ok
}

// Outcome of an evidence read that did not fail.
Proof :: enum u8 {
	Unproven,
	Proven,
	Shadowed,
	Changed,
}

// One evidence session. Its fields stay inside this package.
Held :: distinct rawptr

Grant_Body :: #type proc(user: rawptr, proof: Proof, identity: reg.Release_Identity, tree_digest: string, held: Held)
Revoke_Body :: #type proc(user: rawptr)

@(private)
File_Pin :: struct {
	data: []u8,
	meta: Meta,
}

// Everything one proof depends on. The identity views verified.
@(private)
Gathered :: struct {
	proof:                             Proof,
	index, sidecar, manifest, project: File_Pin,
	verified:                          reg.Verified,
	tree_digest:                       [64]u8,
}

@(private)
Session :: struct {
	id:                            string,
	user_root, project_root:       Path,
	user, project:                 Store,
	user_present, project_present: bool,
	same_base:                     bool,
	transaction:                   i32,
	first:                         Gathered,
	allocator:                     runtime.Allocator,
}

@(private)
destroy_gathered :: proc(g: ^Gathered, a: runtime.Allocator) {
	delete(g.index.data, a)
	delete(g.sidecar.data, a)
	delete(g.manifest.data, a)
	delete(g.project.data, a)
	reg.destroy_verified(&g.verified)
	g^ = {}
}

@(private)
same_pin :: proc(a, b: File_Pin) -> bool {
	return a.meta.device == b.meta.device && a.meta.inode == b.meta.inode && a.meta.mode == b.meta.mode && bytes.equal(a.data, b.data)
}

// Any registration of the ID shadows it, whether or not it is visible.
@(private)
read_shadow :: proc(s: ^Session, store: ^Store, g: ^Gathered) -> (shadowed: bool, status: reg.Status) {
	check_current(store) or_return
	journal := journal_present(store) or_return
	if journal {return false, .Journal}
	data, meta, found := read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, s.allocator) or_return
	g.project = {data, meta}
	if !found {return false, .Ok}
	doc, decoded := reg.decode(string(data), store.path, s.allocator)
	if decoded != .Ok {return false, decoded}
	defer reg.destroy_document(&doc)
	for &record in doc.records {
		if record.id == s.id {return true, .Ok}
	}
	return false, .Ok
}

// Whether a project registration shadows the user one. An error is never taken
// as absence.
@(private)
project_shadowed :: proc(s: ^Session, g: ^Gathered) -> (shadowed: bool, status: reg.Status) {
	if s.same_base {return false, .Ok}
	if s.project_present {return read_shadow(s, &s.project, g)}
	late: Store
	present := open_store(&late, &s.project_root, false) or_return
	if !present {return false, .Ok}
	defer close_store(&late)
	return read_shadow(s, &late, g)
}

@(private)
entry_is_only :: proc(dir: i32, want: string) -> (only: bool, status: reg.Status) {
	copy_fd := posix.openat(posix.FD(dir), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if copy_fd < 0 {return false, .IO}
	stream := posix.fdopendir(copy_fd)
	if stream == nil {
		posix.close(copy_fd)
		return false, .IO
	}
	defer posix.closedir(stream)
	found := 0
	for {
		plr_errno()^ = 0
		item := posix.readdir(stream)
		if item == nil {break}
		name := string(cstring(rawptr(&item.d_name[0])))
		if name == "." || name == ".." {continue}
		if name != want {return false, .Ok}
		found += 1
	}
	if plr_errno()^ != 0 {return false, .IO}
	return found == 1, .Ok
}

// The data manifest of an inert installed tree. ok is false for any other shape.
@(private)
read_inert_tree :: proc(s: ^Session, g: ^Gathered) -> (ok: bool, status: reg.Status) {
	installed, no_installed := open_child(s.user.dir, INSTALLED_DIR_NAME) or_return
	if no_installed {return false, .Unsafe}
	defer close_fd(installed)
	name: Path
	if !path_add(&name, s.id) {return false, .Invalid_ID}
	root, no_root := open_child(installed, cstring(&name.buf[0])) or_return
	if no_root {return false, .Ok}
	defer close_fd(root)
	before, known := fd_meta(root)
	if !known {return false, .IO}
	if before.uid != owner() || before.mode & 0o022 != 0 || !no_acl(root) {return false, .Unsafe}
	only := entry_is_only(root, string(MANIFEST_NAME)) or_return
	if !only {return false, .Ok}
	listed, found := named_meta(root, MANIFEST_NAME) or_return
	if !found || listed.mode & TYPE_MASK != TYPE_FILE || listed.mode & 0o111 != 0 {return false, .Ok}
	fd := i32(posix.openat(posix.FD(root), MANIFEST_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return false, .Unsafe}
	defer close_fd(fd)
	meta, opened := fd_meta(fd)
	if !opened || meta.mode & 0o022 != 0 || meta.links != 1 || meta.uid != owner() || !no_acl(fd) {
		return false, .Unsafe
	}
	data := read_open(root, fd, MANIFEST_NAME, meta, reg.MAX_MANIFEST_BYTES, s.allocator) or_return
	g.manifest = {data, meta}
	still := entry_is_only(root, string(MANIFEST_NAME)) or_return
	after, after_known := named_meta(installed, cstring(&name.buf[0])) or_return
	if !still || !after_known || after.inode != before.inode || after.device != before.device {
		return false, .Stale
	}
	return true, .Ok
}

// One complete proof read under the held store lock.
@(private)
gather :: proc(s: ^Session, g: ^Gathered) -> (status: reg.Status) {
	g.proof = .Unproven
	// Without a user store there is nothing to approve and nothing to shadow.
	if !s.user_present {return .Ok}
	shadowed := project_shadowed(s, g) or_return
	if shadowed {
		g.proof = .Shadowed
		return .Ok
	}
	check_current(&s.user) or_return
	journal := journal_present(&s.user) or_return
	if journal {return .Journal}
	index, index_meta, indexed := read_private(s.user.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, s.allocator) or_return
	g.index = {index, index_meta}
	if !indexed {return .Ok}
	doc, decoded := reg.decode(string(index), s.user.path, s.allocator)
	if decoded != .Ok {return decoded}
	defer reg.destroy_document(&doc)
	record := reg.find_visible(&doc, s.id)
	if record == nil || !record.enabled || record.source != .Installed {return .Ok}

	verified_dir, no_verified := open_child(s.user.dir, VERIFIED_DIR_NAME) or_return
	if no_verified {return .Ok}
	defer close_fd(verified_dir)
	if !private_dir(verified_dir) {return .Unsafe}
	leaf: Path
	if !path_add(&leaf, s.id) || !path_add(&leaf, ".json") {return .Invalid_ID}
	sidecar, sidecar_meta, present := read_private(verified_dir, cstring(&leaf.buf[0]), MAX_VERIFIED_BYTES, s.allocator) or_return
	g.sidecar = {sidecar, sidecar_meta}
	if !present {return .Ok}
	verified, read := reg.decode_verified(string(sidecar), s.user.path, s.allocator)
	if read == .Invalid_Document {return .Ok}
	if read != .Ok {return read}
	g.verified = verified
	same := reg.same_record(string(index), record, string(sidecar), &g.verified.record, s.allocator) or_return
	if !same {return .Ok}

	inert := read_inert_tree(s, g) or_return
	if !inert {return .Ok}
	version, admitted := reg.admit_manifest(record, g.manifest.data)
	if admitted == .Mismatch || admitted == .Unsupported {return .Ok}
	if admitted != .Ok {return admitted}
	if g.verified.identity.plugin != s.id || g.verified.identity.version != version {return .Ok}
	g.tree_digest = reg.single_file_tree_digest(string(MANIFEST_NAME), g.manifest.meta.mode, g.manifest.data)
	g.proof = string(g.tree_digest[:]) == g.verified.tree_digest ? .Proven : .Changed
	return .Ok
}

// Reread everything and compare with the proof handed to the body.
still_proven :: proc(held: Held) -> (same: bool, status: reg.Status) {
	s := cast(^Session)rawptr(held)
	again: Gathered
	defer destroy_gathered(&again, s.allocator)
	gather(s, &again) or_return
	return again.proof == .Proven && s.first.proof == .Proven &&
		same_pin(again.index, s.first.index) && same_pin(again.sidecar, s.first.sidecar) &&
		same_pin(again.manifest, s.first.manifest) && same_pin(again.project, s.first.project), .Ok
}

// The store directory identity, without taking any lock.
@(private)
store_identity :: proc(root: ^Path) -> (meta: Meta, present: bool, status: reg.Status) {
	dir, missing := walk(path_text(root)) or_return
	if missing {return {}, false, .Ok}
	defer close_fd(dir)
	m, ok := fd_meta(dir)
	if !ok {return {}, false, .IO}
	return m, true, .Ok
}

// An existing transaction lock must be a private single-link 0600 file.
@(private)
check_transaction_lock :: proc(store: ^Store) -> reg.Status {
	_, found := named_meta(store.dir, TRANSACTION_LOCK_NAME) or_return
	if !found {return .Ok}
	fd := i32(posix.openat(posix.FD(store.dir), TRANSACTION_LOCK_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Unsafe}
	defer close_fd(fd)
	_, private := private_file(fd)
	return private ? .Ok : .Unsafe
}

// Validate the store, then take its exclusive transaction lock while no
// registry lock is held. fd is -1 when the store is absent.
@(private)
lock_transaction :: proc(root: ^Path) -> (fd: i32, status: reg.Status) {
	store: Store
	present := open_store(&store, root, false) or_return
	if !present {return -1, .Ok}
	// Only the directory is needed, so the registry lock is dropped first.
	close_fd(store.lock)
	store.lock = -1
	defer close_store(&store)
	lock := i32(posix.openat(posix.FD(store.dir), TRANSACTION_LOCK_NAME, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if lock >= 0 {
		if posix.fchmod(posix.FD(lock), transmute(posix.mode_t)u16(0o600)) != .OK {
			close_fd(lock)
			return -1, .IO
		}
	} else {
		if plr_errno()^ != EEXIST {return -1, .IO}
		lock = i32(posix.openat(posix.FD(store.dir), TRANSACTION_LOCK_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if lock < 0 {return -1, .Unsafe}
	}
	keep := false
	defer if !keep {close_fd(lock)}
	if _, private := private_file(lock); !private {return -1, .Unsafe}
	acquire(lock, true) or_return
	keep = true
	return lock, .Ok
}

@(private)
close_session :: proc(s: ^Session) {
	destroy_gathered(&s.first, s.allocator)
	if s.user_present {close_store(&s.user)}
	if s.project_present {close_store(&s.project)}
	close_fd(s.transaction)
}

// Shared registry locks in stable directory identity order.
@(private)
open_stores :: proc(s: ^Session) -> reg.Status {
	user_meta, user_found := store_identity(&s.user_root) or_return
	project_meta: Meta
	project_found := false
	if !s.same_base {
		project_meta, project_found = store_identity(&s.project_root) or_return
	}
	project_first := user_found && project_found &&
		(project_meta.device < user_meta.device || (project_meta.device == user_meta.device && project_meta.inode < user_meta.inode))
	if project_first {
		s.project_present = open_store(&s.project, &s.project_root, false) or_return
	}
	s.user_present = open_store(&s.user, &s.user_root, false) or_return
	if !project_first && !s.same_base {
		s.project_present = open_store(&s.project, &s.project_root, false) or_return
	}
	return .Ok
}

@(private)
directory_identity :: proc(text: string) -> (meta: Meta, status: reg.Status) {
	path: Path
	resolve_dir(text, &path) or_return
	info: posix.stat_t
	if posix.stat(cstring(&path.buf[0]), &info) != .OK {return {}, .IO}
	return meta_of(info), .Ok
}

// Read the grant evidence for id and hand it to body under lock. Without commit
// nothing is created. With commit the user transaction lock is held as well.
with_grant :: proc(
	home, work, id: string,
	commit: bool,
	user: rawptr,
	body: Grant_Body,
	allocator: runtime.Allocator,
) -> (
	status: reg.Status,
) {
	if !reg.valid_id(id) {return .Invalid_ID}
	s := Session{id = id, transaction = -1, allocator = allocator}
	s.user.dir, s.user.lock, s.project.dir, s.project.lock = -1, -1, -1, -1
	store_root(home, &s.user_root) or_return
	store_root(work, &s.project_root) or_return
	home_meta := directory_identity(home) or_return
	work_meta := directory_identity(work) or_return
	s.same_base = home_meta.device == work_meta.device && home_meta.inode == work_meta.inode

	defer close_session(&s)
	if commit {
		s.transaction = lock_transaction(&s.user_root) or_return
	}
	open_stores(&s) or_return
	if s.user_present {check_transaction_lock(&s.user) or_return}
	gather(&s, &s.first) or_return
	identity: reg.Release_Identity
	digest := ""
	if s.first.proof == .Proven {
		identity = s.first.verified.identity
		digest = string(s.first.tree_digest[:])
	}
	body(user, s.first.proof, identity, digest, Held(rawptr(&s)))
	return .Ok
}

// Revocation needs no evidence. A valid store, when present, is locked at the
// commit stage only and an absent one stays absent.
with_revocation :: proc(home: string, commit: bool, user: rawptr, body: Revoke_Body) -> reg.Status {
	root: Path
	store_root(home, &root) or_return
	transaction: i32 = -1
	defer close_fd(transaction)
	if commit {
		transaction = lock_transaction(&root) or_return
	} else {
		store: Store
		present := open_store(&store, &root, false) or_return
		if present {
			defer close_store(&store)
			check_transaction_lock(&store) or_return
		}
	}
	body(user)
	return .Ok
}
