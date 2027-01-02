#+build darwin
// Installed and ephemeral execution. The admitted definition bytes are lent to
// runhost through its catalog host boundary.
package pkgstore_local

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import fpl "../../flowplan"
import ph "../../planhost"
import runhost "../../runhost"
import store "../../pkgstore"
import view "../../pkgview"

@(private)
Selected :: struct {
	paths:       Paths,
	coord:       runhost.Catalog_Coord,
	source:      []u8,
	revision:    [32]u8,
	instance:    [32]u8,
	lock_digest: string, // "" for an ephemeral run
}

@(private)
lend :: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
	s := (^Selected)(ctx)
	out^ = {coord = s.coord, source = s.source, revision = s.revision, instance = s.instance}
	return .Ok
}

// An installed run stays bound to the lockfile it was admitted under.
@(private)
recheck :: proc(ctx: rawptr) -> runhost.Catalog_Status {
	s := (^Selected)(ctx)
	if s.lock_digest == "" {return .Ok}
	lock, problem := read_lockfile(s.paths.lock_root)
	if problem != "" {return .Corrupt}
	if lock.digest != s.lock_digest || journal_pending(s.paths) {return .Conflict}
	return .Ok
}

@(private)
give_back :: proc(ctx: rawptr) -> bool {
	return true
}

// One input parameter: the binding and its --param argument.
@(private)
Param :: struct {
	name, value, argument: string,
}

// Every member of the input file in key order, or a refusal. Nothing partial.
@(private)
read_inputs :: proc(w: ^Work, path: string) -> ([]Param, string) {
	if path == "" {return nil, ""}
	full := lexical(w.env.cwd, path)
	if full == "" {return nil, OUT_OF_MEMORY}
	data, result := read_path(full)
	if result != .Found {return nil, "cannot read the input file"}
	bad := "input file must be a JSON object of strings"
	o, ok := parse_document(data)
	if !ok {return nil, bad}
	keys := sorted_keys(o)
	if len(keys) != len(o) {return nil, OUT_OF_MEMORY}
	out, failed := make([]Param, len(keys))
	if failed != nil {return nil, OUT_OF_MEMORY}
	for key, i in keys {
		value, is_text := o[key].(json.String)
		if !is_text || strings.contains(key, "=") {return nil, bad}
		argument, err := strings.concatenate({key, "=", value})
		if err != nil {return nil, OUT_OF_MEMORY}
		out[i] = {key, value, argument}
	}
	if !complete(w) {return nil, OUT_OF_MEMORY}
	return out, ""
}

// An admitted run that has had no effect yet.
@(private)
Prepared :: struct {
	selected: Selected,
	root:     string, // the run store, not yet created
	request:  runhost.Request,
}

// Bind the inputs, admit the plan and build the request. Writes nothing.
@(private)
prepare_run :: proc(w: ^Work, o: Options, paths: Paths, source: []u8, lock_digest: string, out: ^Prepared) -> (code: int, err: string) {
	params, input_problem := read_inputs(w, o.input)
	if input_problem != "" {return 1, input_problem}
	set: ph.Input_Set
	for param in params {
		if ph.input_add_binding(&set, param.name, param.value) != .None {return 1, "unsupported input"}
	}
	plan, diagnostic := ph.open_inputs(source, ph.input_view(&set), ph.local_caps(len(o.grant) > 0), context.allocator)
	if diagnostic.code != .None {return 1, "workflow definition is not admitted for execution"}
	summary, summarized := fpl.summary(&plan)
	if !summarized {
		fpl.release(&plan)
		return 1, "workflow definition is not admitted for execution"
	}
	out.selected = Selected{paths = paths, source = source, revision = summary.revision, instance = summary.instance, lock_digest = lock_digest}
	id := strings.clone(summary.id)
	fpl.release(&plan)

	authority := view.sha256_raw(transmute([]u8)paths.store_root)
	copy(out.selected.coord.authority[:], authority[:16])
	out.selected.coord.id = id
	out.selected.coord.sequence = 1

	root := o.run_store
	if root != "" {
		root = lexical(w.env.cwd, root)
	} else if paths.scope == SCOPE_USER {
		root = join(paths.lock_root, USER_RUN_STORE)
	} else {
		root = join(paths.lock_root, RUN_STORE_DIRECTORY)
	}
	out.root = root

	args := make([dynamic]string)
	token := fmt.aprintf("%s/%s/%d", view.hex_text(out.selected.coord.authority[:], ""), id, out.selected.coord.sequence)
	run_id := fmt.aprintf("%d", time.time_to_unix_nano(time.now()))
	append(&args, "--store", root, "--run-id", run_id, runhost.CATALOG_OPTION, token)
	for param in params {append(&args, "--param", param.argument)}
	append(&args, ..o.grant)
	// A lost argument must not reach the parser as a shorter request.
	if !complete(w) {return 1, OUT_OF_MEMORY}
	request, kind := runhost.parse_request("run", args[:])
	if kind != .Ok {return 2, "unsupported run options"}
	out.request = request
	if !complete(w) {return 1, OUT_OF_MEMORY}
	return 0, ""
}

// Run the definition and let runhost write its report. The exit code is its.
@(private)
start :: proc(w: ^Work, o: Options, paths: Paths, source: []u8, lock_digest: string) -> (code: int, err: string) {
	prepared: Prepared
	if status, problem := prepare_run(w, o, paths, source, lock_digest, &prepared); problem != "" {return status, problem}
	fd, found := open_dir(prepared.root, true)
	if found != .Found {return 1, "unsafe run store"}
	close_fd(fd)
	// lifetime: prepared outlives catalog_main, which borrows the host.
	host := runhost.Catalog_Host{ctx = &prepared.selected, begin = lend, revalidate = recheck, release = give_back}
	// The run may share its allocator with other threads; the latch is not for them.
	context.allocator = w.strict.backing
	context.temp_allocator = context.allocator
	return runhost.catalog_main(prepared.request, &host), ""
}

@(private)
installed_definition :: proc(w: ^Work, paths: Paths, name: string) -> (source: []u8, lock_digest: string, err: string) {
	guard, present, problem := guard_take(paths, false)
	if problem != "" {return nil, "", problem}
	// Held until the rows are read. An absent guard closes nothing.
	defer guard_release(&guard)
	pending := journal_pending(paths)
	lock, lock_problem := read_lockfile(paths.lock_root)
	entry, installed := find_entry(lock, name)
	if !complete(w) {return nil, "", OUT_OF_MEMORY}

	db: rawptr
	_, database := path_kind(w.env.db_path)
	state: store.Sync_State
	if database == .Found {
		opened: bool
		db, opened = open_database(w.env.db_path)
		if !opened {return nil, "", "cannot open the package database"}
		read: bool
		state, read = sync_state(db, paths)
		if !read {
			close_database(db)
			return nil, "", "corrupt package database"
		}
	}
	defer close_database(db)
	outcome, reason := store.decide({
		verb = .Run,
		lock_valid = lock_problem == "",
		pending = pending,
		installed = installed,
		synced = store.is_synced(state, lock.digest),
	})
	if outcome != .Admitted {
		#partial switch reason {
		case .Invalid_Lock: return nil, "", lock_problem
		case .Pending_Transaction: return nil, "", "package store has an interrupted transaction"
		case .Not_Installed: return nil, "", fmt.aprintf("package %s is not installed", name)
		}
		return nil, "", UNSYNCED_HINT
	}
	if db == nil || !present {return nil, "", UNSYNCED_HINT}

	rows, ok := query(db, "SELECT workflow_id, definition_json, content_digest FROM package_workflows WHERE store_scope=?1 AND store_root=?2 AND package_name=?3 AND active=1 ORDER BY workflow_id", {paths.scope, paths.store_root, entry.name})
	if !ok {return nil, "", "corrupt package database"}
	if len(rows) == 0 {return nil, "", UNSYNCED_HINT}
	if !complete(w) {return nil, "", OUT_OF_MEMORY}
	return choose(rows, entry.name, lock.digest)
}

@(private)
choose :: proc(rows: [][]Cell, name, lock_digest: string) -> ([]u8, string, string) {
	ids, failed := make([]string, len(rows))
	if failed != nil {return nil, "", OUT_OF_MEMORY}
	for row, i in rows {
		id, ok := text_cell(row, 0)
		if !ok {return nil, "", "corrupt package database"}
		ids[i] = id
	}
	at, chosen := store.select_workflow(ids, name)
	if !chosen {
		return nil, "", fmt.aprintf("installed package '%s' contains multiple workflows (%s); run one directly with 'noko run <workflow-id>'", name, strings.join(ids, ", "))
	}
	definition, is_blob := text_cell(rows[at], 1)
	digest, is_text := text_cell(rows[at], 2)
	if !is_blob || !is_text || hex_sha256(transmute([]u8)definition) != digest {return nil, "", "corrupt package database"}
	return transmute([]u8)definition, lock_digest, ""
}

// Stage an unadopted package into TEMP tables of an in-memory database, so no
// persistent database or store is touched.
@(private)
ephemeral_definition :: proc(w: ^Work, path: string) -> (source: []u8, err: string) {
	candidate, refused := admit_path(w, path)
	if refused != "" {return nil, refused}
	db, opened := open_database(MEMORY_DATABASE)
	if !opened {return nil, "cannot open the package database"}
	defer close_database(db)
	failed := "staging the package workflows failed"
	if !execute_sql(db, TEMPORARY_SCHEMA) {return nil, failed}
	for workflow in candidate.workflows {
		if !view.valid_workflow_id(workflow.id) {return nil, "unsupported workflow definition"}
		if !execute_sql(db, "INSERT INTO temp_package_workflows VALUES(?1,?2,?3,?4)", {candidate.name, workflow.id, workflow.bytes, hex_sha256(workflow.bytes)}) {
			return nil, failed
		}
	}
	rows, ok := query(db, "SELECT workflow_id, definition_json, content_digest FROM temp_package_workflows ORDER BY workflow_id")
	if !ok || len(rows) == 0 {return nil, failed}
	// A lost workflow must not leave another one as the only choice.
	if !complete(w) {return nil, OUT_OF_MEMORY}
	definition, _, problem := choose(rows, candidate.name, "")
	return definition, problem
}
