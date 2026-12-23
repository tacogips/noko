#+build darwin
// Install, link, unlink, uninstall, update and trust over one private store.
// Decisions come from the pure package. Nothing here runs plugin code.
package pluginregistry_local

import "base:runtime"
import "core:fmt"
import "core:sys/posix"
import reg ".."

@(private)
RENAME_EXCL :: u32(4)
@(private)
NOKO_DIR :: ".noko"
@(private)
PLUGINS_DIR :: "plugins"
@(private)
LAYOUT_DIRS := [?]cstring{"installed", "config", "state", "logs"}

foreign import plr_system "system:c"

@(default_calling_convention = "c")
foreign plr_system {
	@(private, link_name = "renameatx_np")
	plr_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

// The resolved caller directories and the selected store root.
@(private)
Location :: struct {
	home, work, base, root: Path,
}

@(private)
locate :: proc(request: reg.Request, home: string, at: ^Location) -> reg.Status {
	resolve_dir(request.working_dir == "" ? "." : request.working_dir, &at.work) or_return
	if len(home) > 0 && home[0] == '/' {
		status := resolve_dir(home, &at.home)
		if status != .Ok && request.scope == .User {return status}
		if status != .Ok {at.home = {}}
	}
	if request.scope == .User && at.home.n == 0 {return .Invalid_Directory}
	base := reg.base_dir(request.scope, path_text(&at.home), path_text(&at.work))
	if !path_add(&at.base, base) {return .Invalid_Directory}
	store_path(base, &at.root) or_return
	// A project store must not be a second name of the user store.
	if request.scope == .Project && at.home.n > 0 {
		device, inode, found := identity(path_text(&at.work))
		home_device, home_inode, home_found := identity(path_text(&at.home))
		if found && home_found && device == home_device && inode == home_inode {return .Invalid_Directory}
	}
	return .Ok
}

// What one operation admitted before and under the lock.
@(private)
Operation :: struct {
	request:  reg.Request,
	source:   Source_Pin,
	// The registered content that was verified again.
	existing: Source_Pin,
	digest:   [64]u8,
	uri:      string,
	managed:  string,
	intent:   reg.Intent,
}

@(private)
destroy_operation :: proc(op: ^Operation, a: runtime.Allocator) {
	destroy_source(&op.source, a)
	destroy_source(&op.existing, a)
	delete(op.uri, a)
}

// Admits the named source directory and describes it for the decision.
@(private)
prepare_source :: proc(op: ^Operation, at: ^Location, a: runtime.Allocator) -> reg.Status {
	op.source = admit_source(op.request.source, path_text(&at.home), path_text(&at.work), a) or_return
	source := path_text(&op.source.root)
	id := reg.inspect_manifest(op.source.data) or_return
	op.uri = reg.file_uri(source, a) or_return
	op.intent.candidate = {
		id         = id,
		digest     = reg.digest_hex(op.source.data, &op.digest),
		root_path  = source,
		source_uri = op.uri,
	}
	name := op.request.op == .Update ? op.request.id : id
	op.managed = fmt.tprintf("%s/installed/%s", path_text(&at.root), name)
	if !reg.valid_path(op.managed) {return .Limit}
	op.intent.managed = op.managed
	return .Ok
}

// Whether the registered content still verifies. A missing record or one that
// this verb cannot use is left for the decision to refuse.
@(private)
verify_existing :: proc(op: ^Operation, doc: ^reg.Document, a: runtime.Allocator) -> reg.Status {
	#partial switch op.request.op {
	case .Uninstall, .Update, .Trust:
	case:
		return .Ok
	}
	record := reg.find_visible(doc, op.request.id)
	if record == nil || !reg.local_record(record) {return .Ok}
	if record.source != .Installed && op.request.op != .Trust {return .Ok}
	pin, status := read_source(record.root_path, a)
	if status == .Invalid_Source {return .Mismatch}
	if status != .Ok {return status}
	op.existing = pin
	_, admitted := reg.admit_manifest(record, pin.data)
	if admitted == .Mismatch {return .Ok}
	if admitted != .Ok {return admitted}
	op.intent.current = true
	return .Ok
}

// Decides and publishes under the exclusive lock of an existing store.
@(private)
commit :: proc(op: ^Operation, store: ^Store, a: runtime.Allocator) -> reg.Status {
	recover(store, a) or_return
	index: Index
	defer delete(index.data, a)
	index.data, index.meta, index.found = read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, a) or_return
	doc := reg.empty_document(a)
	defer reg.destroy_document(&doc)
	if index.found {
		decoded, status := reg.decode(string(index.data), store.path, a)
		if status != .Ok {return status}
		doc = decoded
	}
	verify_existing(op, &doc, a) or_return
	op.intent.now = current_instant()
	changed := reg.decide(&doc, op.intent, false) or_return

	sources := make([dynamic]^Source_Pin, context.temp_allocator)
	if op.source.data != nil {append(&sources, &op.source)}
	// A managed copy moves during replacement, so its tree pin binds it.
	if op.existing.data != nil && op.request.op == .Trust {append(&sources, &op.existing)}
	adm := Admission{pins = make([dynamic]Pin, a), sources = sources[:], allocator = a}
	defer destroy_admission(&adm)
	if !changed {return revalidate(store, index, &adm)}

	data := reg.encode(&doc, a) or_return
	defer delete(data)
	// Never publish an index that a later operation would refuse.
	check := reg.decode(string(data[:]), store.path, a) or_return
	reg.destroy_document(&check)

	#partial switch op.request.op {
	case .Install:
		return replace_copy(store, index, data[:], &adm, op.intent.candidate.id, {}, op.source.data)
	case .Update, .Uninstall:
		verified := Tree {
			present = true,
			dir     = op.existing.dir_meta.inode,
			file    = op.existing.file.inode,
			digest  = text_digest(op.existing.data),
		}
		manifest := op.request.op == .Update ? op.source.data : nil
		return replace_copy(store, index, data[:], &adm, op.request.id, verified, manifest)
	}
	return publish(store, index, data[:], &adm)
}

@(private)
make_private_dir :: proc(parent: i32, name: cstring) -> (i32, bool) {
	if posix.mkdirat(posix.FD(parent), name, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false}
	fd, opened := open_directory(parent, name)
	if !opened {return -1, false}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o700)) != .OK {
		close_fd(fd)
		return -1, false
	}
	return fd, true
}

// Removes a staged layout created by this call. It holds only known names.
@(private)
remove_layout :: proc(parent: i32, name: cstring, nested: bool, id: string) {
	top, opened := open_directory(parent, name)
	if !opened {return}
	defer {
		close_fd(top)
		_ = posix.unlinkat(posix.FD(parent), name, {.REMOVEDIR})
	}
	if nested {
		remove_layout(top, PLUGINS_DIR, false, id)
		return
	}
	if installed, ok := open_directory(top, "installed"); ok {
		if id != "" {_ = remove_tree(installed, id)}
		close_fd(installed)
	}
	for child in LAYOUT_DIRS {
		_ = posix.unlinkat(posix.FD(top), child, {.REMOVEDIR})
	}
	_ = posix.unlinkat(posix.FD(top), LOCK_NAME, {})
	_ = posix.unlinkat(posix.FD(top), INDEX_NAME, {})
}

// The empty private layout, the first index and for install the managed copy.
@(private)
fill_layout :: proc(dir: i32, data: []u8, id: string, manifest: []u8) -> reg.Status {
	for child in LAYOUT_DIRS {
		fd, made := make_private_dir(dir, child)
		if !made {return .IO}
		status := reg.Status.Ok
		if child == "installed" && manifest != nil {
			status = write_tree(fd, temp_c(id), manifest)
		}
		synced := posix.fsync(posix.FD(fd)) == .OK
		close_fd(fd)
		if status != .Ok {return status}
		if !synced {return .IO}
	}
	write_private(dir, LOCK_NAME, {}) or_return
	return write_private(dir, INDEX_NAME, data)
}

// Publishes a complete new store by one exclusive rename of its first missing
// component. raced reports that another writer created it first.
@(private)
initialize :: proc(op: ^Operation, at: ^Location, a: runtime.Allocator) -> (raced: bool, status: reg.Status) {
	doc := reg.empty_document(a)
	defer reg.destroy_document(&doc)
	op.intent.now = current_instant()
	_ = reg.decide(&doc, op.intent, false) or_return
	data := reg.encode(&doc, a) or_return
	defer delete(data)
	root := path_text(&at.root)
	check := reg.decode(string(data[:]), root, a) or_return
	reg.destroy_document(&check)

	base, base_missing := walk(path_text(&at.base)) or_return
	if base_missing {return false, .Invalid_Directory}
	defer close_fd(base)
	noko, noko_missing := open_child(base, NOKO_DIR) or_return
	defer close_fd(noko)
	parent := noko_missing ? base : noko
	leaf: cstring = noko_missing ? NOKO_DIR : PLUGINS_DIR

	name := unused_name(parent, ".plugins-init") or_return
	stage := temp_c(name)
	manifest := op.request.op == .Install ? op.source.data : nil
	id := manifest != nil ? op.intent.candidate.id : ""
	published := false
	top, made := make_private_dir(parent, stage)
	if !made {return false, .IO}
	defer {
		close_fd(top)
		if !published {remove_layout(parent, stage, noko_missing, id)}
	}
	if noko_missing {
		plugins, ok := make_private_dir(top, PLUGINS_DIR)
		if !ok {return false, .IO}
		status = fill_layout(plugins, data[:], id, manifest)
		synced := posix.fsync(posix.FD(plugins)) == .OK
		close_fd(plugins)
		if status != .Ok {return false, status}
		if !synced {return false, .IO}
	} else {
		fill_layout(top, data[:], id, manifest) or_return
	}
	if posix.fsync(posix.FD(top)) != .OK {return false, .IO}
	source_current(&op.source, a) or_return
	if fault_hit(.Rename) {return false, .IO}
	if plr_renameatx(parent, stage, parent, leaf, RENAME_EXCL) != 0 {
		exists := plr_errno()^ == EEXIST
		return exists, exists ? .Busy : .IO
	}
	published = true
	if fault_hit(.Dir_Sync) || posix.fsync(posix.FD(parent)) != .OK {return false, .Uncertain}
	store: Store
	present, opened := open_store(&store, &at.root, true)
	if opened != .Ok || !present {return false, .Uncertain}
	defer close_store(&store)
	current, _, found, read := read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, a)
	defer delete(current, a)
	if read != .Ok || !found || string(current) != string(data[:]) {return false, .Uncertain}
	return false, .Ok
}

@(private)
lifecycle :: proc(request: reg.Request, home: string, a: runtime.Allocator) -> reg.Status {
	if request.explicit && !request.confirmed {return .Unconfirmed}
	at: Location
	locate(request, home, &at) or_return
	op := Operation {
		request = request,
		intent = {
			verb = request.op,
			id = request.id,
			tier = request.tier,
			explicit = request.explicit,
			confirmed = request.confirmed,
		},
	}
	defer destroy_operation(&op, a)
	#partial switch request.op {
	case .Install, .Link, .Update:
		prepare_source(&op, &at, a) or_return
	}
	// A second pass covers a store that another writer initialized meanwhile.
	for _ in 0 ..< 2 {
		store: Store
		present := open_store(&store, &at.root, true) or_return
		if present {
			defer close_store(&store)
			return commit(&op, &store, a)
		}
		if request.op != .Install && request.op != .Link {return .Not_Registered}
		raced, status := initialize(&op, &at, a)
		if !raced {return status}
	}
	return .Busy
}
