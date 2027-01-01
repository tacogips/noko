#+build darwin
package main

// The direct `noko workflow import` and `workflow export` commands. Parsing and
// the batch rule live in workflowcli and the transaction in catalog. This host
// finds import sources, places export files and words the refusals. See
// docs/migration/noko-operator-gaps.md.

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import fp "../../flowplan"
import pdfcli "../../pdfcli"
import ph "../../planhost"
import workflowcli "../../workflowcli"

@(private = "file")
BUNDLE_FILE :: "workflow.json"
@(private = "file")
STAGE_PREFIX :: ".noko-export-"
@(private = "file")
RENAME_EXCL :: 0x4

@(private = "file")
TOO_MANY :: "workflow import accepts at most 8 workflows in one batch"
@(private = "file")
TOO_LARGE :: "workflow import accepts at most 4 MiB in one batch"
@(private = "file")
UNKNOWN_COMMIT :: "commit outcome unknown; run noko workflow list before retrying"
@(private = "file")
NOT_PRINTED :: "the import was committed but its reply could not be built; run noko workflow list"
@(private = "file")
NOT_JSON :: "only JSON workflow definitions are supported"
@(private = "file")
NO_MEMORY :: "not enough memory to import"

// One definition file to load. name is the path that diagnostics report.
@(private)
Source :: struct {
	name, file: string,
}

@(private)
current_directory :: proc(a: mem.Allocator) -> (string, bool) {
	buffer: [CATALOG_PATH_MAX]u8
	if posix.getcwd(raw_data(buffer[:]), len(buffer)) == nil {
		return "", false
	}
	// A refused copy would leave "", which turns a relative path into one at the root.
	directory, err := strings.clone_from_cstring(cstring(raw_data(buffer[:])), a)
	return directory, err == nil
}

// A diagnostic is never empty, because an empty one means success. A refused
// join answers NO_MEMORY instead.
@(private = "file")
diagnose :: proc(a: mem.Allocator, parts: ..string) -> string {
	text, err := strings.concatenate(parts, a)
	return text if err == nil && text != "" else NO_MEMORY
}

@(private = "file")
load_failure :: proc(source, reason: string, a: mem.Allocator) -> string {
	return diagnose(a, "failed importing '", source, "': ", reason)
}

@(private = "file")
cannot_inspect :: proc(path: string, a: mem.Allocator) -> string {
	return diagnose(a, "cannot inspect '", path, "'")
}

// The seam of the cleanup tests. A nil procedure is the real release. A
// replacement releases too and may then report an error.
@(private)
Walk_Release :: struct {
	data:     rawptr, // lifetime: owned by the test that set it
	close:    proc(data: rawptr, fd: i32) -> bool,
	closedir: proc(data: rawptr, handle: posix.DIR) -> bool,
	// Asked at the end of a stream. true makes it end in a read failure.
	read_failed: proc(data: rawptr) -> bool,
}

@(private, thread_local)
walk_release: Walk_Release

@(private = "file")
release_walk_fd :: proc(fd: i32) -> bool {
	if walk_release.close != nil {return walk_release.close(walk_release.data, fd)}
	return posix.close(posix.FD(fd)) == .OK
}

@(private = "file")
release_stream :: proc(handle: posix.DIR) -> bool {
	if walk_release.closedir != nil {return walk_release.closedir(walk_release.data, handle)}
	return posix.closedir(handle) == .OK
}

// The directory that holds the leaf of an absolute path, opened from the root
// one component at a time without following links. A parent that does not
// release cleanly fails the walk, and nothing is left open.
@(private)
open_leaf_parent :: proc(path: string, a: mem.Allocator) -> (fd: i32, leaf: cstring, ok: bool) {
	slash := strings.last_index_byte(path, '/')
	current := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if current < 0 {
		return -1, nil, false
	}
	rest := path[:slash]
	for part in strings.split_iterator(&rest, "/") {
		if part == "" {
			continue
		}
		name, name_error := strings.clone_to_cstring(part, a)
		next := i32(-1)
		if name_error == nil {
			next = i32(posix.openat(posix.FD(current), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		}
		released := release_walk_fd(current)
		if !released && next >= 0 {
			_ = release_walk_fd(next)
			return -1, nil, false
		}
		current = next
		if current < 0 {
			return -1, nil, false
		}
	}
	last, last_error := strings.clone_to_cstring(path[slash + 1:], a)
	if last_error != nil {
		_ = release_walk_fd(current)
		return -1, nil, false
	}
	return current, last, true
}

// Sees one entry name. The name borrows the stream's buffer and ends with this
// call, so keeping it means copying it. false stops the listing.
@(private)
Entry_Visitor :: #type proc(ctx: rawptr, name: string) -> bool

// Visits the entries of an open directory except "." and "..", in directory
// order, without allocating. fd stays open and its link is never followed. false
// means a refused visit, a failed read or a stream that did not release, and the
// caller must then discard what it collected.
// lifetime: ctx is borrowed until this returns.
@(private)
visit_entry_names :: proc(fd: i32, visit: Entry_Visitor, ctx: rawptr) -> bool {
	copy_fd := posix.openat(posix.FD(fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if copy_fd < 0 {
		return false
	}
	handle := posix.fdopendir(copy_fd)
	if handle == nil {
		_ = release_walk_fd(i32(copy_fd))
		return false
	}
	visited := stream_names(handle, visit, ctx)
	released := release_stream(handle)
	return visited && released
}

@(private = "file")
stream_names :: proc(handle: posix.DIR, visit: Entry_Visitor, ctx: rawptr) -> bool {
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(handle)
		if entry == nil {
			failed := posix.errno() != .NONE
			if walk_release.read_failed != nil && walk_release.read_failed(walk_release.data) {failed = true}
			return !failed
		}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." {
			continue
		}
		if !visit(ctx, name) {
			return false
		}
	}
}

// Every name in found is owned by it.
@(private = "file")
Name_List :: struct {
	found:     [dynamic]string,
	allocator: mem.Allocator,
}

@(private = "file")
keep_name :: proc(ctx: rawptr, name: string) -> bool {
	list := (^Name_List)(ctx)
	kept, clone_error := strings.clone(name, list.allocator)
	if clone_error != nil {
		return false
	}
	if _, err := append(&list.found, kept); err != nil {
		delete(kept, list.allocator)
		return false
	}
	return true
}

// Entry names of an open directory in byte order. fd stays open. Names are
// returned only when the listing and the release of its stream succeeded.
@(private)
entry_names :: proc(fd: i32, a: mem.Allocator) -> (names: []string, ok: bool) {
	list := Name_List{make([dynamic]string, a), a}
	exact: []string
	listed := visit_entry_names(fd, keep_name, &list)
	if listed {
		copied, copy_error := make([]string, len(list.found), a)
		listed = copy_error == nil
		if listed {
			copy(copied, list.found[:])
			slice.sort(copied)
			exact = copied
		}
	}
	if !listed {
		for name in list.found {
			delete(name, a)
		}
	}
	delete(list.found)
	return exact, listed
}

@(private = "file")
add_source :: proc(sources: ^[dynamic]Source, name, file: string) -> (diagnostic: string) {
	if len(sources) >= catalog.default_limits().max_items {
		return TOO_MANY
	}
	if _, err := append(sources, Source{name, file}); err != nil {
		return "cannot collect the import sources"
	}
	return ""
}

// The mode of one entry below fd without following it. A missing entry is zero.
@(private)
entry_mode :: proc(fd: i32, name: cstring) -> (mode: posix.mode_t, ok: bool) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(fd), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return {}, posix.errno() == .ENOENT
	}
	return st.st_mode, true
}

// darwin's d_name, without its NUL.
@(private = "file")
NAME_BYTES :: 1023

// One entry name held by value, so that a listing allocates nothing per entry.
@(private = "file")
Entry_Name :: struct {
	size:  int,
	bytes: [NAME_BYTES + 1]u8, // NUL ended
}

@(private = "file")
entry_name :: proc(text: string) -> (name: Entry_Name, ok: bool) {
	if len(text) > NAME_BYTES {return}
	name.size = copy(name.bytes[:NAME_BYTES], text)
	return name, true
}

// Both borrow the value they are given.
@(private = "file")
name_text :: proc(name: ^Entry_Name) -> string {return string(name.bytes[:name.size])}
@(private = "file")
name_c :: proc(name: ^Entry_Name) -> cstring {return cstring(raw_data(name.bytes[:]))}

// A bundle holds workflow.json and nothing else, because the catalog stores one
// self-contained document. Nothing is dropped silently. Of a bundle's entries
// only the first bad one and the first extra one in byte order are kept.
@(private = "file")
Bundle_Scan :: struct {
	fd:                  i32,
	has_bad, bad_link:   bool, // bad: not inspectable, or a link
	has_stray:           bool, // stray: any other name
	bad, stray:          Entry_Name,
}

@(private = "file")
visit_bundle_entry :: proc(ctx: rawptr, text: string) -> bool {
	scan := (^Bundle_Scan)(ctx)
	name := entry_name(text) or_return
	st: posix.stat_t
	seen := posix.fstatat(posix.FD(scan.fd), name_c(&name), &st, {.SYMLINK_NOFOLLOW}) == .OK
	if (!seen || posix.S_ISLNK(st.st_mode)) && (!scan.has_bad || text < name_text(&scan.bad)) {
		scan.has_bad, scan.bad_link, scan.bad = true, seen, name
	}
	if text != BUNDLE_FILE && (!scan.has_stray || text < name_text(&scan.stray)) {
		scan.has_stray, scan.stray = true, name
	}
	return true
}

// false when the bundle could not be listed.
@(private = "file")
scan_bundle :: proc(fd: i32) -> (scan: Bundle_Scan, listed: bool) {
	scan.fd = fd
	listed = visit_entry_names(fd, visit_bundle_entry, &scan)
	return
}

// A link or a failed look comes before an extra entry.
@(private = "file")
bundle_refusal :: proc(scan: ^Bundle_Scan, path: string, a: mem.Allocator) -> (diagnostic: string) {
	if scan.has_bad {
		full, full_error := strings.concatenate({path, "/", name_text(&scan.bad)}, a)
		if full_error != nil {return NO_MEMORY}
		if !scan.bad_link {return cannot_inspect(full, a)}
		return diagnose(a, "import directory contains symlink: ", full)
	}
	if scan.has_stray {
		return load_failure(path, diagnose(a, "the catalog cannot store '", name_text(&scan.stray), "'"), a)
	}
	return ""
}

@(private = "file")
Entry_Fault :: enum u8 {
	None,
	Uninspectable,
	Link,
	Not_Json,
	Definition_Link, // the bundle's workflow.json is a link
	Bundle,          // the bundle holds a bad or an extra entry
}

// One source of a listing, by name.
@(private = "file")
Kept :: struct {
	name:   Entry_Name,
	bundle: bool,
}

// What one level of a directory keeps: the sources that come first in byte
// order, one more than the batch still takes as the witness of too many, and
// the first failing entry. lifetime: kept is owned by the caller.
@(private = "file")
Directory_Scan :: struct {
	fd:         i32,
	kept:       []Kept,
	count:      int,
	fault:      Entry_Fault,
	fault_name: Entry_Name,
	bundle:     Bundle_Scan, // of the failing bundle
}

@(private = "file")
note_fault :: proc(scan: ^Directory_Scan, name: ^Entry_Name, fault: Entry_Fault) -> bool {
	if scan.fault != .None && name_text(name) >= name_text(&scan.fault_name) {return false}
	scan.fault, scan.fault_name = fault, name^
	return true
}

@(private = "file")
keep_source :: proc(scan: ^Directory_Scan, name: ^Entry_Name, bundle: bool) {
	text := name_text(name)
	at := scan.count
	for at > 0 && text < name_text(&scan.kept[at - 1].name) {at -= 1}
	if at == len(scan.kept) {return}
	scan.count = min(scan.count + 1, len(scan.kept))
	copy(scan.kept[at + 1:scan.count], scan.kept[at:scan.count - 1])
	scan.kept[at] = {name^, bundle}
}

@(private = "file")
visit_source_entry :: proc(ctx: rawptr, text: string) -> bool {
	scan := (^Directory_Scan)(ctx)
	name := entry_name(text) or_return
	mode, ok := entry_mode(scan.fd, name_c(&name))
	switch {
	case !ok:
		note_fault(scan, &name, .Uninspectable)
	case posix.S_ISLNK(mode):
		note_fault(scan, &name, .Link)
	case posix.S_ISREG(mode):
		switch workflowcli.import_name(text) {
		case .Ignored:
		case .Unsupported:
			note_fault(scan, &name, .Not_Json)
		case .Json:
			keep_source(scan, &name, false)
		}
	case posix.S_ISDIR(mode):
		child := i32(posix.openat(posix.FD(scan.fd), name_c(&name), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		if child < 0 {
			note_fault(scan, &name, .Uninspectable)
			return true
		}
		inner, inner_ok := entry_mode(child, BUNDLE_FILE)
		switch {
		case !inner_ok:
			note_fault(scan, &name, .Uninspectable)
		case posix.S_ISLNK(inner):
			note_fault(scan, &name, .Definition_Link)
		case posix.S_ISREG(inner):
			bundle, listed := scan_bundle(child)
			switch {
			case !listed:
				note_fault(scan, &name, .Uninspectable)
			case bundle.has_bad || bundle.has_stray:
				if note_fault(scan, &name, .Bundle) {scan.bundle = bundle}
			case:
				keep_source(scan, &name, true)
			}
		}
		if !release_walk_fd(child) {
			note_fault(scan, &name, .Uninspectable)
		}
	}
	return true
}

@(private = "file")
fault_refusal :: proc(scan: ^Directory_Scan, path: string, a: mem.Allocator) -> (diagnostic: string) {
	full, full_error := strings.concatenate({path, "/", name_text(&scan.fault_name)}, a)
	if full_error != nil {return NO_MEMORY}
	switch scan.fault {
	case .Uninspectable:
		return cannot_inspect(full, a)
	case .Link:
		return diagnose(a, "import directory contains symlink: ", full)
	case .Not_Json:
		return load_failure(full, NOT_JSON, a)
	case .Definition_Link:
		return diagnose(a, "import directory contains symlink: ", full, "/", BUNDLE_FILE)
	case .Bundle:
		return bundle_refusal(&scan.bundle, full, a)
	case .None:
	}
	return ""
}

// One level of a directory that is not itself a bundle. It refuses what an
// in order walk would refuse first.
@(private = "file")
scan_directory :: proc(fd: i32, path: string, sources: ^[dynamic]Source, a: mem.Allocator) -> (diagnostic: string) {
	room := max(catalog.default_limits().max_items - len(sources), 0)
	kept, kept_error := make([]Kept, room + 1, a)
	if kept_error != nil {return NO_MEMORY}
	defer delete(kept, a)
	scan := Directory_Scan{fd = fd, kept = kept}
	if !visit_entry_names(fd, visit_source_entry, &scan) {
		return cannot_inspect(path, a)
	}
	too_many := scan.count == len(kept) &&
		(scan.fault == .None || name_text(&kept[room].name) < name_text(&scan.fault_name))
	if too_many {return TOO_MANY}
	if scan.fault != .None {return fault_refusal(&scan, path, a)}
	if scan.count == 0 {
		return diagnose(a, "no workflow files or bundles found in '", path, "'")
	}
	for &source in kept[:scan.count] {
		full, full_error := strings.concatenate({path, "/", name_text(&source.name)}, a)
		if full_error != nil {return NO_MEMORY}
		file := full
		if source.bundle {
			definition, definition_error := strings.concatenate({full, "/", BUNDLE_FILE}, a)
			if definition_error != nil {return NO_MEMORY}
			file = definition
		}
		if refused := add_source(sources, full, file); refused != "" {
			return refused
		}
	}
	return ""
}

// The sources of one argument, appended in name order. Only the selection is
// held, however many entries a directory has.
@(private)
discover :: proc(cwd, argument: string, sources: ^[dynamic]Source, a: mem.Allocator) -> (diagnostic: string) {
	path, valid := definition_cli_path(cwd, argument, a)
	if !valid {
		return cannot_inspect(argument, a)
	}
	parent, leaf, opened := open_leaf_parent(path, a)
	if !opened {
		return cannot_inspect(path, a)
	}
	first := len(sources^)
	refused := discover_import_at(parent, leaf, path, sources, a)
	if !release_walk_fd(parent) && refused == "" {refused = cannot_inspect(path, a)}
	if refused != "" {
		_ = resize(sources, first) // shrinking does not allocate
	}
	return refused
}

@(private = "file")
discover_import_at :: proc(parent: i32, leaf: cstring, path: string, sources: ^[dynamic]Source, a: mem.Allocator) -> string {
	st: posix.stat_t
	if posix.fstatat(posix.FD(parent), leaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		return cannot_inspect(path, a)
	}
	if posix.S_ISLNK(st.st_mode) {
		return diagnose(a, "import path must not be a symlink: ", path)
	}
	if posix.S_ISREG(st.st_mode) {
		if workflowcli.import_name(string(leaf)) == .Unsupported {
			return load_failure(path, NOT_JSON, a)
		}
		return add_source(sources, path, path)
	}
	if !posix.S_ISDIR(st.st_mode) {
		return diagnose(a, "import path is neither a file nor a directory: ", path)
	}
	fd := i32(posix.openat(posix.FD(parent), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fd < 0 {
		return cannot_inspect(path, a)
	}
	refused := inspect_import_directory(fd, path, sources, a)
	if !release_walk_fd(fd) && refused == "" {return cannot_inspect(path, a)}
	return refused
}

@(private = "file")
inspect_import_directory :: proc(fd: i32, path: string, sources: ^[dynamic]Source, a: mem.Allocator) -> string {
	mode, mode_ok := entry_mode(fd, BUNDLE_FILE)
	if !mode_ok {
		return cannot_inspect(path, a)
	}
	if posix.S_ISREG(mode) {
		bundle, listed := scan_bundle(fd)
		if !listed {
			return cannot_inspect(path, a)
		}
		if refused := bundle_refusal(&bundle, path, a); refused != "" {
			return refused
		}
		definition, definition_error := strings.concatenate({path, "/", BUNDLE_FILE}, a)
		if definition_error != nil {
			return NO_MEMORY
		}
		return add_source(sources, path, definition)
	}
	return scan_directory(fd, path, sources, a)
}

// Load and compile one source. The reason is empty on success.
@(private = "file")
load_entry :: proc(source: Source, a: mem.Allocator) -> (entry: catalog.Import_Entry, reason: string) {
	bytes, loaded := workflow_cli_load(source.file, a)
	if !loaded {
		return {}, "cannot read input file"
	}
	id, _, _, parsed := workflowcli.definition_facts(string(bytes), a)
	if !parsed || id == "" {
		return {}, "invalid workflow definition"
	}
	plan, found, compile_error := catalog.compile_candidate(id, bytes, ph.definition_caps(), context.allocator)
	if compile_error != .None {
		text: string
		if found.code != .None {
			text = fmt.aprintf("workflow validation failed: %v", found.code, allocator = a)
		} else {
			text = fmt.aprintf("workflow validation failed: %v", compile_error, allocator = a)
		}
		// An empty reason would admit the zero entry.
		return {}, text if text != "" else NO_MEMORY
	}
	fp.release(&plan)
	return {id = id, bytes = bytes}, ""
}

@(private = "file")
refusal_message :: proc(outcome: workflowcli.Import_Outcome, id: string, a: mem.Allocator) -> string {
	switch outcome {
	case .Repeated, .Exists:
		return diagnose(a, "workflow '", id, "' already exists")
	case .Ownership:
		text := workflow_cli_refusal_message(.Ownership, id, "", a)
		return text if text != "" else NO_MEMORY
	case .Deleted:
		return diagnose(a, "workflow '", id, "' was deleted and cannot be imported")
	case .Create, .Overwrite:
	}
	return "invalid workflow command"
}

// Opens the catalog for one transfer. A nonzero code has been explained.
@(private)
Import_Acquire :: #type proc(data: rawptr) -> (access: Catalog_Access, owner: catalog.Owner, code: int)

// lifetime: data is borrowed for the synchronous transfer.
@(private)
Transfer_Host :: struct {
	data:    rawptr,
	acquire: Import_Acquire,
	close:   proc(data: rawptr, owner: ^catalog.Owner) -> (catalog.Close_State, catalog.Error),
	release: proc(fd: i32, data: rawptr) -> bool,
}

// Strings are literals or backed by the command arena through reporting.
@(private)
Transfer_Result :: struct {
	reply, diagnostic:            string,
	code:                         int,
	parent_failed, catalog_failed: bool,
}

@(private = "file")
CATALOG_UNCLEAN :: "catalog did not close cleanly"

@(private = "file")
transfer_acquire :: proc(host: Transfer_Host, need: Catalog_Need) -> (Catalog_Access, catalog.Owner, int) {
	if host.acquire != nil {return host.acquire(host.data)}
	return catalog_cli_acquire(need, "catalog root unavailable\n")
}

@(private = "file")
transfer_close_owner :: proc(host: Transfer_Host, owner: ^catalog.Owner) -> (consumed, clean: bool) {
	quarantined := owner.quarantined
	state: catalog.Close_State
	err: catalog.Error
	if host.close != nil {
		state, err = host.close(host.data, owner)
	} else {
		state, err = catalog.close_checked(owner)
	}
	return state == .Closed || state == .Cleanup_Failed, state == .Closed && err == .None && !quarantined
}

@(private = "file")
transfer_close_roots :: proc(host: Transfer_Host, root: catalog.Verified_Root) -> bool {
	release := host.release
	if release == nil {release = catalog_release_folder}
	return catalog_close_root_with(root, release, host.data)
}

@(private)
transfer_report :: proc(result: Transfer_Result) -> int {
	if result.diagnostic != "" {_ = workflow_cli_say(result.diagnostic)}
	if result.parent_failed {_ = workflow_cli_say("export parent close failed")}
	if result.catalog_failed {_ = workflow_cli_say(CATALOG_UNCLEAN)}
	if result.code != 0 {return result.code}
	if result.diagnostic != "" || result.parent_failed || result.catalog_failed || result.reply == "" {return 1}
	return 0 if pdfcli.write_all(.Out, result.reply) else 1
}

workflow_import_run :: proc(request: workflowcli.Request, a: mem.Allocator) -> int {
	return transfer_report(workflow_import(request, a, {}))
}

// Classify an import outcome after consuming the owner and eligible roots.
// A retained owner and its roots stay fenced until process exit.
@(private)
finish_import :: proc(host: Transfer_Host, owner: ^catalog.Owner, root: catalog.Verified_Root,
	refusal: catalog.Import_Refusal, err: catalog.Error, entries: []catalog.Import_Entry, a: mem.Allocator,
) -> Transfer_Result {
	consumed, clean := transfer_close_owner(host, owner)
	if consumed && !transfer_close_roots(host, root) {clean = false}
	if err == .Unknown {return {diagnostic = UNKNOWN_COMMIT, code = 1, catalog_failed = !clean}}
	if err != .None {return {code = catalog_exit(err), catalog_failed = !clean}}
	if refusal.refused {
		return {diagnostic = refusal_message(refusal.outcome, entries[refusal.at].id, a), code = 1, catalog_failed = !clean}
	}
	if !clean {return {diagnostic = "the import was committed but catalog cleanup failed; run noko workflow list", code = 1}}
	return {}
}

@(private)
workflow_import :: proc(request: workflowcli.Request, a: mem.Allocator, host: Transfer_Host) -> Transfer_Result {
	cwd, have_cwd := current_directory(a)
	if !have_cwd {
		return {diagnostic = "cannot read the working directory", code = 1}
	}
	sources, sources_error := make([dynamic]Source, a)
	if sources_error != nil {return {diagnostic = "cannot collect the import sources", code = 1}}
	for argument in request.paths {
		if refused := discover(cwd, argument, &sources, a); refused != "" {
			return {diagnostic = refused, code = 1}
		}
	}
	// Every source is read and compiled before any storage is opened.
	// Both arrays exist before any source is loaded or the catalog is opened.
	entries, entries_refused := make([]catalog.Import_Entry, len(sources), a)
	records, records_refused := make([]catalog.Import_Record, len(sources), a)
	if entries_refused != nil || records_refused != nil {
		return {diagnostic = "cannot hold the import sources", code = 1}
	}
	total := 0
	for source, i in sources {
		entry, reason := load_entry(source, a)
		if reason != "" {
			return {diagnostic = load_failure(source.name, reason, a), code = 1}
		}
		total += len(entry.bytes)
		if total > catalog.default_limits().max_total_bytes {
			return {diagnostic = TOO_LARGE, code = 1}
		}
		entries[i] = entry
	}

	access, owner, acquired := transfer_acquire(host, .Write)
	if acquired != 0 {
		return {code = acquired}
	}
	refusal, err := catalog.import_batch(&owner, workflow_cli_caller(request), entries, request.overwrite, records, a)
	result := finish_import(host, &owner, access.root, refusal, err, entries, a)
	if result.code != 0 {return result}
	items, items_error := make([]workflowcli.Imported, len(entries), a)
	if items_error != nil {
		return {diagnostic = NOT_PRINTED, code = 1}
	}
	for record, i in records {
		digest := workflow_cli_digest_text(record.revision, a)
		if digest == "" {
			return {diagnostic = NOT_PRINTED, code = 1}
		}
		items[i] = {id = entries[i].id, digest = digest, revision = record.sequence}
	}
	text, built := workflowcli.format_imported(items, request.output, a)
	if !built || text == "" {
		return {diagnostic = NOT_PRINTED, code = 1}
	}
	return {reply = text}
}

// Open the directory at an absolute path for writing an export. Missing
// components are created private, no link is followed and no catalog directory
// is entered.
@(private = "file")
open_destination :: proc(root: catalog.Verified_Root, path: string, a: mem.Allocator) -> (fd: i32, ok: bool) {
	fd = i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	if fd < 0 {
		return -1, false
	}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == "" {
			continue
		}
		name, name_error := strings.clone_to_cstring(part, a)
		if name_error != nil {
			_ = release_walk_fd(fd)
			return -1, false
		}
		next := i32(posix.openat(posix.FD(fd), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		if next < 0 && posix.errno() == .ENOENT {
			// Another process may create it first. The open below still refuses a link.
			made := posix.mkdirat(posix.FD(fd), name, {.IRUSR, .IWUSR, .IXUSR}) == .OK || posix.errno() == .EEXIST
			if made {
				next = i32(posix.openat(posix.FD(fd), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
			}
		}
		if !release_walk_fd(fd) {
			if next >= 0 {_ = release_walk_fd(next)}
			return -1, false
		}
		fd = next
		st: posix.stat_t
		if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK || is_catalog_directory(root, st) {
			if fd >= 0 {
				_ = release_walk_fd(fd)
			}
			return -1, false
		}
	}
	return fd, true
}

// Publish text at a file or as DIR/workflow.json in one rename, so the target
// holds its old state or the whole new content. Empty on success.
@(private = "file")
place_export :: proc(
	root: catalog.Verified_Root,
	destination, text: string,
	bundle: bool,
	a: mem.Allocator,
	files: File_Write,
	parent_failed: ^bool,
) -> string {
	directory, leaf_name := destination, BUNDLE_FILE
	if !bundle {
		slash := strings.last_index_byte(destination, '/')
		directory, leaf_name = destination[:slash], destination[slash + 1:]
	}
	parent, opened := open_destination(root, directory, a)
	if !opened {
		return "invalid export destination"
	}
	published, diagnostic := place_export_held(parent, directory, leaf_name, text, bundle, a, files)
	released := release_walk_fd(parent)
	return export_parent_result(published, diagnostic, released, parent_failed)
}

// Classifies the final close after the held-parent operation.
@(private)
export_parent_result :: proc(published: bool, diagnostic: string, released: bool, parent_failed: ^bool = nil) -> string {
	if parent_failed != nil {parent_failed^ = !released && diagnostic != ""}
	if released || diagnostic != "" {return diagnostic}
	if published {return "the complete export was published, but its parent close failed"}
	return "invalid export destination"
}

// Borrows parent through stage cleanup and, after rename, parent sync.
@(private = "file")
place_export_held :: proc(parent: i32, directory, leaf_name, text: string, bundle: bool, a: mem.Allocator, files: File_Write) -> (bool, string) {
	if bundle {
		st: posix.stat_t
		if posix.fstat(posix.FD(parent), &st) != .OK || st.st_uid != posix.geteuid() || st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} != {} {
			return false, "export directory must be private"
		}
	}
	leaf, leaf_error := strings.clone_to_cstring(leaf_name, a)
	if leaf_error != nil {return false, "invalid export destination"}
	current: posix.stat_t
	exists := posix.fstatat(posix.FD(parent), leaf, &current, {.SYMLINK_NOFOLLOW}) == .OK
	if !exists && posix.errno() != .ENOENT {
		return false, "invalid export destination"
	}
	if exists && bundle {
		return false, "export destination already exists"
	}
	if exists && !posix.S_ISREG(current.st_mode) {
		return false, "unsafe export target"
	}
	// The replaced file keeps its permissions, set on the held staged file.
	permissions: Maybe(posix.mode_t)
	if exists {
		permissions = current.st_mode & {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
	}
	holder, holding := private_dir_open(parent, STAGE_PREFIX, files)
	if !holding {
		return false, "export publication failed"
	}
	published := false
	staged, complete := create_new_file(holder.fd, PRIVATE_STAGE, transmute([]u8)text, files, permissions)
	if complete {
		if files.publish != nil {
			files.publish(files.data, holder.fd, PRIVATE_STAGE)
		}
		if still_at(holder.fd, PRIVATE_STAGE, staged) {
			published = dc_renameatx(holder.fd, PRIVATE_STAGE, parent, leaf, 0 if exists else RENAME_EXCL) == 0
		}
	}
	// A published stage is consumed: its name is not looked at again.
	if !published {
		_ = remove_new_file(holder.fd, PRIVATE_STAGE, staged, files)
	}
	if !private_dir_close(&holder, files) {
		report_left("export staging", directory, &holder)
	}
	if !published {
		return false, "export publication failed"
	}
	if posix.fsync(posix.FD(parent)) != .OK {
		return true, "the complete export was published, but its parent sync failed"
	}
	return true, ""
}

workflow_export_run :: proc(request: workflowcli.Request, a: mem.Allocator) -> int {
	return transfer_report(workflow_export(request, a, {}))
}

@(private)
workflow_export :: proc(request: workflowcli.Request, a: mem.Allocator, host: Transfer_Host) -> Transfer_Result {
	access, owner, code := transfer_acquire(host, .Read)
	if code != 0 {
		return {code = code}
	}
	root := access.root
	caller := workflow_cli_caller(request)
	found, err := catalog.registry_detail(&owner, caller, request.id, true, a, require_complete_file = true)
	consumed, clean := transfer_close_owner(host, &owner)
	result: Transfer_Result
	if err == .None || err == .Missing {
		result = export_selected(root, request, a, caller, found, err, clean)
	}
	// Placement compares both identities while the folders are still held.
	if consumed && !transfer_close_roots(host, root) {clean = false}
	if err != .None && err != .Missing {
		result.code = catalog_exit(err)
	}
	if !clean {
		if result.code != 0 {
			result.catalog_failed = true
		} else if result.reply != "" && (request.has_file || request.has_dir) {
			return {diagnostic = "the complete export was published, but catalog cleanup failed", code = 1}
		} else {
			return {diagnostic = CATALOG_UNCLEAN, code = 1}
		}
	}
	return result
}

@(private = "file")
export_selected :: proc(root: catalog.Verified_Root, request: workflowcli.Request, a: mem.Allocator,
	caller: catalog.Caller, found: catalog.Registry_Detail, err: catalog.Error, owner_clean: bool,
) -> Transfer_Result {
	record: workflowcli.Record_Meta
	if err == .None {
		record = {
			id = request.id, present = true, live = true, own_authority = true, source_kind = .User,
			user_owned = true, claimed = found.head.claimed, active = found.head.active, revision = found.head.sequence,
		}
	}
	admission := workflowcli.decide_show(record, request.scope, {read = caller.read, source = caller.source})
	if admission != .None {
		diagnostic := workflow_cli_refusal_message(admission, request.id, "", a)
		return {diagnostic = diagnostic if diagnostic != "" else NO_MEMORY, code = 1}
	}
	if !owner_clean {return {}}

	cwd := ""
	if request.has_file || request.has_dir {
		have_cwd: bool
		if cwd, have_cwd = current_directory(a); !have_cwd {
			return {diagnostic = "invalid export destination", code = 1}
		}
	}
	parent_failed := false
	output, diagnostic := workflow_export_reply(root, cwd, string(found.bytes), request, a, parent_failed = &parent_failed)
	return {reply = output, diagnostic = diagnostic, code = 1 if diagnostic != "" else 0, parent_failed = parent_failed}
}

// Everything an export does after its catalog read. The whole reply is built
// before anything is placed, so a refusal leaves no stage and no changed
// destination, and it returns nothing to print.
@(private)
workflow_export_reply :: proc(
	root: catalog.Verified_Root,
	cwd, source: string,
	request: workflowcli.Request,
	a: mem.Allocator,
	files := File_Write{},
	parent_failed: ^bool = nil,
) -> (output, diagnostic: string) {
	if parent_failed != nil {parent_failed^ = false}
	if !request.has_file && !request.has_dir {
		result, ok := workflowcli.format_exported(request.id, source, request.output, request.compact, a, a)
		if !ok {
			return "", "unsupported definition source"
		}
		return result, ""
	}
	text, ok := workflowcli.render_definition(source, request.compact, a, a)
	if !ok {
		return "", "unsupported definition source"
	}
	argument := request.dir if request.has_dir else request.file
	destination, valid := definition_cli_path(cwd, argument, a)
	if !valid {
		return "", "invalid export destination"
	}
	printed := argument
	if argument[0] != '/' {
		print_error: mem.Allocator_Error
		printed, print_error = strings.concatenate({cwd, "/", argument}, a)
		if print_error != nil {return "", "cannot build the export reply; nothing was written"}
	}
	reply, built := workflowcli.format_exported_path(request.id, printed, request.has_dir, request.output, a)
	if printed == "" || !built || reply == "" {
		return "", "cannot build the export reply; nothing was written"
	}
	if refused := place_export(root, destination, text, request.has_dir, a, files, parent_failed); refused != "" {
		return "", refused
	}
	return reply, ""
}
