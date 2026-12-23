#+build darwin
// Process entry of `noko plugin list|enable|disable|log`. Descriptors, locks,
// the clock and publication stay inside this package.
package pluginregistry_local

import "base:runtime"
import "core:bytes"
import "core:sys/posix"
import "core:time"
import reg ".."

// argv starts at the operation word. Output is written only after the whole
// operation has succeeded.
process_main :: proc(args: []string) -> int {
	out := make([dynamic]u8)
	defer delete(out)
	diag := make([dynamic]u8)
	defer delete(diag)
	home := posix.getenv("HOME")
	code := run(args, string(home), &out, &diag, context.allocator)
	if !write_all(1, out[:]) {code = 1}
	_ = write_all(2, diag[:])
	return code
}

@(private)
report :: proc(diag: ^[dynamic]u8, status: reg.Status) {
	append(diag, "noko plugin: error: ")
	append(diag, reg.status_text(status))
	append(diag, "\n")
}

@(private)
run :: proc(args: []string, home: string, out, diag: ^[dynamic]u8, a: runtime.Allocator) -> int {
	request, ok := reg.parse_args(args)
	if !ok {
		report(diag, .Usage)
		return 2
	}
	status := reg.Status.Ok
	named := request.op != .List && request.op != .Install && request.op != .Link && request.op != .Search
	if request.op == .Search {
		status = reg.search(request.query, request.format, out)
	} else if named && !reg.valid_id(request.id) {
		status = .Invalid_ID
	} else if reg.is_lifecycle(request.op) {
		status = lifecycle(request, home, a)
	} else {
		status = execute(request, home, out, diag, a)
	}
	if status != .Ok {
		clear(out)
		clear(diag)
		report(diag, status)
		return 1
	}
	return 0
}

// Pinned manifest inputs of this operation.
@(private)
Pin :: struct {
	root:          string,
	data:          []u8,
	device, inode: u64,
}

@(private)
Admission :: struct {
	pins:      [dynamic]Pin,
	// New or re-approved directories, borrowed from the lifecycle operation.
	sources:   []^Source_Pin,
	// This operation owns the transaction journal that is present.
	journaled: bool,
	allocator: runtime.Allocator,
}

@(private)
destroy_admission :: proc(adm: ^Admission) {
	for pin in adm.pins {delete(pin.data, adm.allocator)}
	delete(adm.pins)
}

@(private)
admit :: proc(user: rawptr, record: ^reg.Record) -> (version: string, status: reg.Status) {
	adm := cast(^Admission)user
	data, meta := read_manifest(record.root_path, adm.allocator) or_return
	if _, err := append(&adm.pins, Pin{record.root_path, data, meta.device, meta.inode}); err != nil {
		delete(data, adm.allocator)
		return "", .Memory
	}
	return reg.admit_manifest(record, data)
}

// The index bytes and identity that were read under the lock.
@(private)
Index :: struct {
	data:  []u8,
	meta:  Meta,
	found: bool,
}

// Root, lock, index, journal absence and every pinned manifest are unchanged.
@(private)
revalidate :: proc(store: ^Store, index: Index, adm: ^Admission) -> reg.Status {
	check_current(store) or_return
	journal := journal_present(store) or_return
	if journal && !adm.journaled {return .Journal}
	for source in adm.sources {
		source_current(source, adm.allocator) or_return
	}
	data, meta, found := read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, adm.allocator) or_return
	defer delete(data, adm.allocator)
	if found != index.found {return .Stale}
	if found && (meta.device != index.meta.device || meta.inode != index.meta.inode || !bytes.equal(data, index.data)) {
		return .Stale
	}
	for pin in adm.pins {
		again, now := read_manifest(pin.root, adm.allocator) or_return
		same := now.device == pin.device && now.inode == pin.inode && bytes.equal(again, pin.data)
		delete(again, adm.allocator)
		if !same {return .Stale}
	}
	return .Ok
}

@(private)
current_instant :: proc() -> reg.Instant {
	nanos := time.time_to_unix_nano(time.now())
	return {nanos / 1_000_000_000, u32(nanos % 1_000_000_000)}
}

@(private)
STORE_SUFFIX :: "/.noko/plugins"

// The selected store root below the one caller directory of the scope.
@(private)
store_path :: proc(base: string, root: ^Path) -> reg.Status {
	if base == "" {return .Invalid_Directory}
	if base != "/" && !path_add(root, base) {return .Invalid_Directory}
	return path_add(root, STORE_SUFFIX) ? .Ok : .Invalid_Directory
}

@(private)
execute :: proc(request: reg.Request, home: string, out, diag: ^[dynamic]u8, a: runtime.Allocator) -> reg.Status {
	work, caller: Path
	resolve_dir(request.working_dir == "" ? "." : request.working_dir, &work) or_return
	if request.scope == .User {
		if len(home) == 0 || home[0] != '/' {return .Invalid_Directory}
		resolve_dir(home, &caller) or_return
	}
	root: Path
	store_path(reg.base_dir(request.scope, path_text(&caller), path_text(&work)), &root) or_return

	store: Store
	writing := request.op == .Enable || request.op == .Disable
	present := open_store(&store, &root, writing) or_return
	if !present {
		if request.op != .List {return .Not_Registered}
		if request.format == .Json {append(out, "[]\n")}
		return .Ok
	}
	defer close_store(&store)

	journal := journal_present(&store) or_return
	index: Index
	defer delete(index.data, a)
	doc := reg.empty_document(a)
	defer reg.destroy_document(&doc)
	if !journal {
		index.data, index.meta, index.found = read_private(store.dir, INDEX_NAME, reg.MAX_DOCUMENT_BYTES, a) or_return
		if index.found {
			decoded, status := reg.decode(string(index.data), path_text(&root), a)
			if status != .Ok {return status}
			doc = decoded
		}
	}
	adm := Admission{pins = make([dynamic]Pin, a), allocator = a}
	defer destroy_admission(&adm)

	switch request.op {
	case .List:
		hidden := reg.list(&doc, request.format, journal, admit, &adm, out) or_return
		revalidate(&store, index, &adm) or_return
		if hidden {
			append(diag, "noko plugin: warning: some registrations need an unsupported trust migration\n")
		}
	case .Enable, .Disable:
		changed := reg.toggle(&doc, request.id, request.op == .Enable, current_instant(), journal, admit, &adm) or_return
		if !changed {return revalidate(&store, index, &adm)}
		data := reg.encode(&doc, a) or_return
		defer delete(data)
		return publish(&store, index, data[:], &adm)
	case .Log:
		reg.log_gate(&doc, request.id, journal) or_return
		log := read_log(&store, request.id, a) or_return
		defer delete(log, a)
		reg.redact_log(log, a, out) or_return
		again := read_log(&store, request.id, a) or_return
		defer delete(again, a)
		if !bytes.equal(log, again) {return .Stale}
		return revalidate(&store, index, &adm)
	case .Install, .Link, .Unlink, .Uninstall, .Update, .Trust, .Search:
		return .Unsupported
	}
	return .Ok
}
