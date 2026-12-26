#+build darwin
// node install and plugin download, action and exec. Every refusal happens
// before the effect it guards. One arena holds all working memory.
package pluginexec_local

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import px ".."
import reg "../../pluginregistry"

NODE_USAGE :: "usage: noko node install <plugin> [--scope auto|project|user] [--registry ID] [--source PATH]"
PLUGIN_USAGE :: "usage: noko plugin download <plugin> [--dry-run] | action <plugin> <action> [--offline] [-- args] | exec [--list|command] [--offline] [--sandbox auto] [--grant-cwd read|write] [-- args] [--scope user|project] [--working-dir DIR]"

@(private)
MAX_SOURCE_MANIFEST :: 1024 * 1024
@(private)
UNSAFE_STORE :: "plugin store is unsafe or malformed"

@(private)
Session :: struct {
	env:  Env,
	out:  strings.Builder,
	diag: strings.Builder,
}

@(private)
say :: proc(s: ^Session, text: ..string) {
	for part in text {strings.write_string(&s.diag, part)}
	strings.write_byte(&s.diag, '\n')
}

@(private)
fail :: proc(s: ^Session, text: ..string) -> int {
	say(s, ..text)
	return EXIT_FAILURE
}

@(private)
usage :: proc(s: ^Session, text: ..string) -> int {
	say(s, ..text)
	return EXIT_USAGE
}

@(private)
absolute :: proc(cwd, path: string) -> string {
	return len(path) > 0 && path[0] == '/' ? path : join(cwd, path)
}

@(private)
resolve_roots :: proc(s: ^Session, work: string) -> (home_root, work_root: string, ok: bool) {
	home_root = store_root(s.env.home) or_return
	work_root = store_root(work) or_return
	return home_root, work_root, true
}

// At most the user and the project store, in that order.
@(private)
Store_Set :: struct {
	slots: [2]Store,
	count: int,
}

// lifetime: the strings and records of a set belong to the operation arena. An
// Admitted points into the set it was read from.
@(private)
stores_of :: proc(set: ^Store_Set) -> []Store {
	return set.slots[:set.count]
}

// A lookup that is not Ok is incomplete: it says nothing about absence.
@(private)
Lookup :: enum u8 {
	Ok,
	Unsafe, // a store is unsafe or malformed
	Lost, // a store or match could not be collected
}

// Count one collection. False when a test loses it.
@(private)
collected :: proc(fault: ^Faults) -> bool {
	if fault == nil {return true}
	fault.collected += 1
	return fault.collected != fault.collect_at
}

// The user store first. A working directory equal to HOME counts once. set
// holds nothing after a failure.
@(private)
load_stores :: proc(home_root, work_root: string, set: ^Store_Set, fault: ^Faults = nil) -> Lookup {
	set^ = {}
	first, ok := load_store(home_root)
	if !ok {return .Unsafe}
	if !collected(fault) {return .Lost}
	set.slots[0], set.count = first, 1
	if work_root != home_root {
		second, loaded := load_store(work_root)
		if !loaded || !collected(fault) {
			set^ = {}
			return .Lost if loaded else .Unsafe
		}
		if !first.present || second.root != first.root {
			set.slots[1], set.count = second, 2
		}
	}
	return .Ok
}

@(private)
LOOKUP_FAILED :: "plugin lookup is incomplete"

@(private)
lookup_text :: proc(l: Lookup) -> string {
	return UNSAFE_STORE if l == .Unsafe else LOOKUP_FAILED
}

@(private)
registered :: proc(stores: []Store, id: string) -> bool {
	for &store in stores {
		if _, found := find_record(&store, id); found {return true}
	}
	return false
}

@(private)
reached :: proc(fault: ^Faults, point: Install_Point) {
	if fault != nil && fault.at != nil {fault.at(fault.data, point)}
}

// Take back one object this install made, or say where it was left. A location
// is only claimed where the outcome establishes it.
@(private)
discard :: proc(s: ^Session, store_path, path: string, owned: Object_Id) {
	result := discard_owned(store_path, path, owned, s.env.fault)
	switch result.outcome {
	case .Removed, .Absent:
	case .Foreign:
		say(s, "plugin store recovery required; another object holds: ", result.location)
	case .Retained:
		say(s, "plugin store recovery required; retained at: ", result.location)
	case .Holder_Left:
		// What the holder contains was not looked at, so nothing is claimed about it.
		say(s, "plugin store recovery required; object removed, its holder remains at: ", result.location)
	case .Unconfirmed:
		say(s, "plugin store recovery required; location unconfirmed, check: ", result.location)
	}
}

// Where an operation prepares what it reads and renders before it changes
// anything. A test may supply it.
@(private)
scratch_of :: proc(fault: ^Faults) -> runtime.Allocator {
	return fault != nil && fault.scratch.procedure != nil ? fault.scratch : context.allocator
}

// Every name an install removes or publishes below one store, prepared and
// checked before the first removal. lifetime: all of them live in the allocator
// of tree_paths.
@(private)
Tree_Paths :: struct {
	installed, stage_name, destination, stage, sidecar: string,
	destination_c, stage_c:                             cstring,
}

// A child of an absolute folder that is one component long, or nothing.
@(private)
child_path :: proc(parent, leaf: string, allocator: runtime.Allocator) -> (string, bool) {
	if len(parent) < 2 || parent[0] != '/' || leaf == "." || leaf == ".." {return "", false}
	if strings.index_byte(leaf, '/') >= 0 || strings.index_byte(leaf, 0) >= 0 || strings.index_byte(parent, 0) >= 0 {return "", false}
	return walk_path(parent, leaf, allocator)
}

@(private)
tree_paths :: proc(root, id: string, allocator: runtime.Allocator) -> (paths: Tree_Paths, ok: bool) {
	if id == "" {return}
	built: Tree_Paths
	built.installed = child_path(root, "installed", allocator) or_return
	stage_name, stage_error := strings.concatenate({".stage.", id}, allocator)
	if stage_error != nil || len(stage_name) != len(".stage.") + len(id) {return}
	built.stage_name = stage_name
	built.destination = child_path(built.installed, id, allocator) or_return
	built.stage = child_path(built.installed, stage_name, allocator) or_return
	verified := child_path(root, "verified-releases", allocator) or_return
	file, file_error := strings.concatenate({id, ".json"}, allocator)
	if file_error != nil || len(file) != len(id) + len(".json") {return}
	built.sidecar = child_path(verified, file, allocator) or_return
	destination_c, destination_error := strings.clone_to_cstring(built.destination, allocator)
	stage_c, copy_error := strings.clone_to_cstring(built.stage, allocator)
	if destination_error != nil || copy_error != nil || destination_c == nil || stage_c == nil {return}
	built.destination_c, built.stage_c = destination_c, stage_c
	return built, true
}

// Remove what an interrupted install left at one prepared name.
@(private)
clear_debris :: proc(fault: ^Faults, path: string, name: cstring) -> bool {
	if fault != nil && fault.removal.remove != nil {return fault.removal.remove(fault.removal.data, path)}
	return remove_named(path, name)
}

// Commit one checked tree. With a release, the serial is re-checked under the
// transaction lock and the watermark advances only after the record exists.
@(private)
install :: proc(
	s: ^Session,
	target_root, home_root: string,
	files: []Tree_File,
	manifest: ^px.Manifest,
	source_uri: string,
	release: ^px.Release,
) -> int {
	// What does not depend on the stores is prepared before a lock or a change.
	scratch := scratch_of(s.env.fault)
	verified := release != nil && target_root == home_root
	facts, problem := install_facts(files, manifest, verified, scratch)
	if problem != "" {return fail(s, problem)}

	if !create_store(home_root) {return fail(s, UNSAFE_STORE)}
	if !create_store(target_root) {return fail(s, UNSAFE_STORE)}
	transaction, held := lock(join(home_root, TRANSACTION_LOCK))
	if !held {return fail(s, "plugin store is busy")}
	defer unlock(transaction)
	index_lock, locked := lock(join(target_root, INDEX_LOCK))
	if !locked {return fail(s, "plugin store is busy")}
	defer unlock(index_lock)

	// Its lock was just taken below it, so a root that is not found is a failed
	// lookup, not an empty store.
	store, loaded := load_store(target_root, s.env.fault != nil ? s.env.fault.locked_root : Lookup_Fault{})
	if !loaded || !store.present {return fail(s, UNSAFE_STORE)}
	_, duplicate := find_record(&store, manifest.id)
	// The next watermark, on disk before any tree changes and renamed only after
	// the index names the plugin.
	staged_serial: Staged_File
	defer close_staged(s, &staged_serial)
	if release != nil {
		serials, known := read_serials(home_root, scratch)
		if !known {return fail(s, "catalog serial state is unreadable")}
		refusal := px.decide_acquire({
			installed     = duplicate,
			build_hooks   = manifest.builds > 0,
			signature_ok  = true,
			serial        = release.catalog_serial,
			stored_serial = serials[release.registry_id],
		})
		if refusal != .None {return fail(s, px.acquire_refusal_text(refusal))}
		serial_text, rendered := render_serials(serials, release.registry_id, release.catalog_serial, scratch)
		if !rendered {return fail(s, "catalog serial state cannot be prepared; nothing was installed")}
		if !stage_file(&staged_serial, .Serial, home_root, SERIALS_NAME, serial_text, s.env.fault, scratch) {
			return fail(s, "catalog serial state cannot be staged; nothing was installed")
		}
	} else if duplicate {
		return fail(s, px.acquire_refusal_text(.Installed))
	}

	preparing := s.env.fault != nil && s.env.fault.paths.procedure != nil ? s.env.fault.paths : scratch
	paths, prepared := tree_paths(store.root, manifest.id, preparing)
	if !prepared {return fail(s, "plugin store paths cannot be prepared; nothing was installed")}
	installed, destination, stage, stage_name := paths.installed, paths.destination, paths.stage, paths.stage_name
	// Under the lock a tree without a record is debris of an interrupted install.
	if !clear_debris(s.env.fault, stage, paths.stage_c) || !clear_debris(s.env.fault, destination, paths.destination_c) {
		return fail(s, UNSAFE_STORE)
	}
	// Every later removal is of an object this call made, known by identity.
	// Another writer may take a public name at any time.
	tree_id, claimed := claim_dir(stage)
	if !claimed {return fail(s, "writing the plugin failed")}
	written := write_tree(stage, files)
	if s.env.fault != nil && s.env.fault.stage_write {written = false}
	moved := Publication.Unpublished
	if written {
		reached(s.env.fault, .Staged)
		moved = rename_in(installed, stage_name, manifest.id)
		if s.env.fault != nil && s.env.fault.tree_sync && moved == .Durable {moved = .Visible}
	}
	switch moved {
	case .Unpublished:
		discard(s, store.root, stage, tree_id)
		return fail(s, "writing the plugin failed")
	case .Visible:
		return fail(s, "plugin files are in place but not confirmed durable; they are kept: ", destination)
	case .Durable:
	}
	spelled := record_json({
		id              = manifest.id,
		root_path       = destination,
		source_uri      = source_uri,
		manifest_digest = string(facts.manifest[:]),
		executables     = manifest.executables,
		digests         = facts.digests,
		installed_at    = now_text(),
	})
	sidecar := paths.sidecar
	published := Publication.Unpublished
	sidecar_id: Object_Id
	if !verified || write_verified(store.root, release, string(facts.tree[:]), spelled, &sidecar_id, s) {
		reached(s.env.fault, .Before_Index)
		// A watermark that could not follow the record stops the publication.
		if release != nil && !file_staged(&staged_serial) {
			say(s, "the staged catalog serial was lost or replaced")
		} else {
			published = publish_record(&store, manifest.id, spelled, s.env.fault, s)
		}
	}
	// Files are removed only when the index certainly does not name them.
	if published == .Unpublished {
		if sidecar_id != {} {discard(s, store.root, sidecar, sidecar_id)}
		discard(s, store.root, destination, tree_id)
		return fail(s, "publishing the plugin record failed")
	}
	// Only after the index names the plugin, or may name it.
	recorded := Commit.Recorded
	if release != nil {
		reached(s.env.fault, .Serial_Published)
		refused := s.env.fault != nil && s.env.fault.serial_rename
		unsynced := s.env.fault != nil && s.env.fault.serial_sync
		recorded = commit_file(s, &staged_serial, refused, unsynced)
		switch recorded {
		case .Refused:
			say(s, "recording the catalog serial failed; the plugin is kept and the recorded serial is unchanged")
		case .Unsynced:
			say(s, "catalog serial written but not confirmed durable; the plugin is kept")
		case .Lost, .Unconfirmed:
			say(s, "the recorded catalog serial could not be confirmed; the plugin is kept, check: ", home_root, "/", SERIALS_NAME)
		case .Recorded:
		}
	}
	if published == .Visible {
		// Still under both locks: report what the index now shows.
		reread, readable := load_store(target_root)
		if readable {
			if _, present := find_record(&reread, manifest.id); present {
				return fail(s, "plugin record published but not confirmed durable; the plugin is kept")
			}
		}
		return fail(s, "plugin publication is uncertain; its files are kept")
	}
	return recorded == .Recorded ? EXIT_OK : EXIT_FAILURE
}

@(private)
Offer :: struct {
	index:    []u8,
	release:  px.Release,
	manifest: px.Manifest,
	archive:  string, // where the archive is fetched from
	route:    Route,
}

// Every manifest and release an operation holds is counted when it is taken and
// when it is released, so a test sees one that stays.
@(private)
held :: proc(fault: ^Faults, manifest: ^px.Manifest) {
	if fault != nil && manifest.arena != nil {fault.acquired += 1}
}

@(private)
release_manifest :: proc(fault: ^Faults, manifest: ^px.Manifest) {
	if fault != nil && manifest.arena != nil {fault.released += 1}
	px.destroy_manifest(manifest)
}

// An offer holds two arenas. Safe on an empty one.
@(private)
destroy_offer :: proc(o: ^Offer, fault: ^Faults = nil) {
	if fault != nil && o.release.arena != nil {fault.released += 1}
	px.destroy_release(&o.release)
	release_manifest(fault, &o.manifest)
}

// A verified release whose signed manifest names the same plugin and version.
@(private)
offer_of :: proc(index: []u8, id: string, catalog: Catalog, fault: ^Faults = nil) -> (offer: Offer, problem: string, lost: bool) {
	// lifetime: both outlive the readers they are passed to.
	verifying, parsing: px.Reader_Memory
	if fault != nil {
		fault.offers += 1
		if fault.offers == fault.lost_offer {
			verifying.fail_at, parsing.fail_at = fault.lost_release_at, fault.lost_manifest_at
		}
	}
	release, status := px.verify_release(index, id, catalog.registry_id, catalog.keys, &verifying)
	if status == .Resource {return offer, LOOKUP_FAILED, true}
	if status != .None {return offer, px.release_error_text(status), false}
	manifest, parsed := px.parse_manifest(release.manifest, &parsing)
	if parsing.lost {
		px.destroy_manifest(&manifest)
		px.destroy_release(&release)
		return offer, LOOKUP_FAILED, true
	}
	if !parsed || manifest.id != release.plugin_id || manifest.version != release.version {
		px.destroy_manifest(&manifest)
		px.destroy_release(&release)
		return offer, "plugin release manifest identity mismatch", false
	}
	// A refused address is reported before anything is offered, dry runs too.
	mirrors := context.allocator
	if fault != nil && fault.offers == fault.lost_offer && fault.lost_mirror.procedure != nil {mirrors = fault.lost_mirror}
	archive, route, lost_address := archive_address(catalog.url, release.archive_url, mirrors)
	if lost_address {
		px.destroy_manifest(&manifest)
		px.destroy_release(&release)
		return offer, LOOKUP_FAILED, true
	}
	if route == .Refused {
		px.destroy_manifest(&manifest)
		px.destroy_release(&release)
		return offer, "invalid release archive address", false
	}
	if fault != nil {fault.acquired += 1}
	held(fault, &manifest)
	return Offer{index, release, manifest, archive, route}, "", false
}

// Download, verify and install one offered release.
@(private)
materialize :: proc(s: ^Session, offer: ^Offer, target_root, home_root: string) -> int {
	archive, problem := fetch_archive(s, offer)
	if problem != "" {return fail(s, problem)}
	matches := hex_of(archive) == offer.release.archive_sha256
	when LOCAL_MUTANT == "skip_archive_digest" {
		matches = true
	}
	if !matches {
		return fail(s, px.release_error_text(.Archive_Mismatch))
	}
	files, extracted := read_archive(archive)
	if !extracted {return fail(s, "plugin archive is invalid")}
	pinned := false
	for file in files {
		if file.path == MANIFEST_NAME {pinned = hex_of(file.data) == offer.release.manifest_sha256}
	}
	if !pinned {return fail(s, px.release_error_text(.Digest_Mismatch))}
	return install(s, target_root, home_root, files, &offer.manifest, offer.release.archive_url, &offer.release)
}

@(private)
acquire :: proc(
	s: ^Session,
	id: string,
	catalog: Catalog,
	stores: []Store,
	target_root, home_root: string,
	dry_run: bool,
) -> int {
	index, unfetched := fetch_index(s, catalog)
	if unfetched != "" {return fail(s, unfetched)}
	offer, problem, _ := offer_of(index, id, catalog, s.env.fault)
	if problem != "" {return fail(s, problem)}
	defer destroy_offer(&offer, s.env.fault)
	serials, known := read_serials(home_root, scratch_of(s.env.fault))
	if !known {return fail(s, "catalog serial state is unreadable")}
	refusal := px.decide_acquire({
		installed     = registered(stores, id),
		build_hooks   = offer.manifest.builds > 0,
		signature_ok  = true,
		serial        = offer.release.catalog_serial,
		stored_serial = serials[offer.release.registry_id],
	})
	if refusal != .None {return fail(s, px.acquire_refusal_text(refusal))}
	if dry_run {
		for part in ([]string{id, "\t", offer.release.version, "\tsha256:", offer.release.archive_sha256, "\tsha256:", offer.release.manifest_sha256, "\n"}) {
			strings.write_string(&s.out, part)
		}
		return EXIT_OK
	}
	return materialize(s, &offer, target_root, home_root)
}

@(private)
node_install :: proc(s: ^Session, argv: []string) -> int {
	request, parsed := px.parse_node_install(argv)
	if !parsed {return usage(s, NODE_USAGE)}
	if request.help {
		strings.write_string(&s.out, NODE_USAGE)
		strings.write_byte(&s.out, '\n')
		return EXIT_OK
	}
	candidate := request.source != "" ? request.source : request.plugin
	directory := absolute(s.env.cwd, candidate)
	if is_regular(join(directory, "noko-package.json")) || is_regular(join(directory, "riela-package.json")) {
		return usage(s, "workflow packages must be installed with noko package install ", candidate)
	}
	home_root, work_root, resolved := resolve_roots(s, s.env.cwd)
	if !resolved {return fail(s, "invalid plugin directory")}
	target := request.scope == .Project ? work_root : home_root

	if request.source == "" && request.registry != "" {
		if !reg.valid_id(request.plugin) {return usage(s, NODE_USAGE)}
		set: Store_Set
		if looked := load_stores(home_root, work_root, &set, s.env.fault); looked != .Ok {return fail(s, lookup_text(looked))}
		stores := stores_of(&set)
		if registered(stores, request.plugin) {return fail(s, px.acquire_refusal_text(.Installed))}
		config, problem := load_config(s.env, s.env.cwd)
		if problem != "" {return fail(s, problem)}
		catalog, configured := config.catalog.?
		if !configured {return fail(s, "plugin catalog endpoint is not configured")}
		if catalog.registry_id != request.registry {return fail(s, "registry is not the configured plugin catalog")}
		return acquire(s, request.plugin, catalog, stores, target, home_root, false)
	}

	source, found := canonical(directory)
	if !found || !is_directory(source) {return fail(s, "plugin source is not a directory")}
	files, readable := read_tree(source, s.env.fault != nil ? &s.env.fault.walk : nil)
	if !readable {return fail(s, "plugin source is unsafe or too large")}
	text := ""
	for file in files {
		if file.path == MANIFEST_NAME && len(file.data) <= MAX_SOURCE_MANIFEST {text = string(file.data)}
	}
	manifest, valid := px.parse_manifest(text)
	if !valid {return fail(s, "invalid plugin manifest")}
	held(s.env.fault, &manifest)
	defer release_manifest(s.env.fault, &manifest)
	if request.source != "" && manifest.id != request.plugin {
		return fail(s, "plugin source does not match requested identifier")
	}
	return install(s, target, home_root, files, &manifest, file_url(source), nil)
}

@(private)
Admitted :: struct {
	store:     ^Store,
	record:    ^reg.Record,
	manifest:  px.Manifest,
	digest_ok: bool,
}

// Read the registered manifest. ok is false when it cannot be read or parsed,
// and lost when that is for lack of memory: the record may declare anything.
// The caller releases the manifest of an admitted record.
@(private)
admit :: proc(store: ^Store, record: ^reg.Record, fault: ^Faults = nil) -> (out: Admitted, ok, lost: bool) {
	// lifetime: outlives the parse.
	parsing: px.Reader_Memory
	reads := context.allocator
	if fault != nil {
		fault.admissions += 1
		if fault.admissions == fault.lost_admission {
			parsing.fail_at = fault.lost_manifest_at
			if fault.lost_read.procedure != nil {reads = fault.lost_read}
		}
	}
	path, joined := walk_path(record.root_path, MANIFEST_NAME, reads)
	if !joined {return out, false, true}
	data, _, status := read_file(path, MAX_SOURCE_MANIFEST, reads)
	if status == .Lost {return out, false, true}
	if status != .Ok {return}
	manifest, parsed := px.parse_manifest(string(data), &parsing)
	if parsing.lost {
		px.destroy_manifest(&manifest)
		return out, false, true
	}
	if !parsed {return}
	held(fault, &manifest)
	digest: [DIGEST_BYTES]u8
	return Admitted{store, record, manifest, reg.digest_hex(data, &digest) == record.digest}, true, false
}

// The bytes of one executable, only while they match the recorded digest.
@(private)
pinned_executable :: proc(a: Admitted, path: string) -> (data: []u8, ok: bool) {
	pins := pinned_binaries(a.store.index, a.record.id) or_return
	want, recorded := pins[path]
	if !recorded {return}
	bytes, mode, status := read_file(join(a.record.root_path, path), MAX_TREE_BYTES)
	if status != .Ok || mode & 0o100 == 0 || hex_of(bytes) != want {return}
	return bytes, true
}

@(private)
launch_facts :: proc(a: Admitted, required: reg.Tier, binary_ok: bool) -> px.Launch_Facts {
	return {
		disabled           = !a.record.enabled,
		manifest_digest_ok = a.digest_ok,
		manifest_id_ok     = a.manifest.id == a.record.id,
		binary_ok          = binary_ok,
		tiered             = a.record.tiered,
		tier               = a.record.tier,
		required           = required,
	}
}

// Run a private copy of the verified bytes, so a later change of the installed
// file cannot reach this launch.
@(private)
launch :: proc(s: ^Session, a: Admitted, data: []u8, args: []string, cwd: string, stream: bool, label: string) -> int {
	state := join(a.store.root, "state")
	// A private name per process, so no lock is held while the child runs.
	own := join(state, strings.concatenate({".pinned.", process_name()}))
	_ = posix.unlink(cstr(own))
	if !create_file(own, data, 0o700) {return fail(s, "pinning the plugin executable failed")}
	defer posix.unlink(cstr(own))
	input: posix.FD = -1
	if !stream {
		buffered: bool
		input, buffered = buffer_input(state)
		if !buffered {return fail(s, "plugin stdin exceeds 8 MiB")}
	}
	if s.env.fault != nil {s.env.fault.launches += 1}
	code, signaled, started := run_child({own, args, cwd, a.record.root_path, a.record.id, input})
	if input >= 0 {posix.close(input)}
	if !started {return fail(s, "starting the plugin failed")}
	if signaled {return fail(s, label, " terminated by signal")}
	return code
}

// Whether the user configuration lets an absent entry point be acquired.
@(private)
may_acquire :: proc(config: Config, offline: bool) -> (Catalog, bool) {
	if offline || !config.auto_install {return {}, false}
	return config.catalog.?
}

// Auto-install brings in only releases without host scopes or hooks.
@(private)
plugin_action :: proc(s: ^Session, r: ^px.Plugin_Request, config: Config, home_root, work_root: string) -> int {
	set: Store_Set
	if looked := load_stores(home_root, work_root, &set, s.env.fault); looked != .Ok {return fail(s, lookup_text(looked))}
	if !registered(stores_of(&set), r.plugin) {
		catalog, allowed := may_acquire(config, r.offline)
		if !allowed {return usage(s, "plugin action not found")}
		index, unfetched := fetch_index(s, catalog)
		if unfetched != "" {return fail(s, unfetched)}
		offer, problem, _ := offer_of(index, r.plugin, catalog, s.env.fault)
		if problem != "" {return fail(s, problem)}
		defer destroy_offer(&offer, s.env.fault)
		action, declared := px.find_action(&offer.manifest, r.name)
		if !declared {return usage(s, "plugin action not found")}
		if len(action.host_scopes) > 0 {return fail(s, "plugin action requires host scopes")}
		if px.has_hooks(&offer.manifest) {return fail(s, "run noko plugin download ", r.plugin)}
		if code := materialize(s, &offer, home_root, home_root); code != EXIT_OK {return code}
		if looked := load_stores(home_root, work_root, &set, s.env.fault); looked != .Ok {return fail(s, lookup_text(looked))}
	}

	// One owned candidate; every other declaration is released and counted.
	chosen: Admitted
	declaring := 0
	defer release_manifest(s.env.fault, &chosen.manifest)
	for &store in stores_of(&set) {
		record := find_record(&store, r.plugin) or_continue
		if !record.enabled {return fail(s, px.launch_refusal_text(.Disabled))}
		admitted, parsed, lost := admit(&store, record, s.env.fault)
		if lost {return fail(s, LOOKUP_FAILED)}
		if !parsed {return fail(s, px.launch_refusal_text(.Manifest_Drift))}
		if _, declared := px.find_action(&admitted.manifest, r.name); declared {
			if !collected(s.env.fault) {
				release_manifest(s.env.fault, &admitted.manifest)
				return fail(s, LOOKUP_FAILED)
			}
			if declaring == 0 {
				chosen = admitted
			} else {
				release_manifest(s.env.fault, &admitted.manifest)
			}
			declaring += 1
		} else {
			// Drift is reported before absence, so tampering is never silent.
			drifted := !admitted.digest_ok
			release_manifest(s.env.fault, &admitted.manifest)
			if drifted {return fail(s, px.launch_refusal_text(.Manifest_Drift))}
		}
	}
	if declaring == 0 {return usage(s, "plugin action not found")}
	action, _ := px.find_action(&chosen.manifest, r.name)
	if len(action.workflow_ids) == 0 {return fail(s, "action has no workflow binding")}
	required, known := px.required_tier(action.host_scopes, false)
	if !known {return fail(s, "invalid plugin host scopes")}
	data, binary_ok := pinned_executable(chosen, action.executable)
	facts := launch_facts(chosen, required, binary_ok)
	facts.ambiguous = declaring > 1
	if refusal := px.decide_launch(facts); refusal != .None {return fail(s, px.launch_refusal_text(refusal))}
	args := slice.concatenate([][]string{action.args, r.options[:r.n_options], r.trailing})
	return launch(s, chosen, data, args, chosen.record.root_path, false, "plugin action")
}

@(private)
list_commands :: proc(s: ^Session, stores: []Store) -> int {
	names := make([dynamic]string)
	for &store in stores {
		for &record in store.document.records {
			if !record.enabled {continue}
			admitted, parsed, lost := admit(&store, &record, s.env.fault)
			// A list without its commands would read as complete.
			if lost {return fail(s, LOOKUP_FAILED)}
			// The names are copied out, so every listed manifest ends here.
			defer release_manifest(s.env.fault, &admitted.manifest)
			refusal := px.Launch_Refusal.Manifest_Drift
			if parsed {
				binary_ok := true
				for path in admitted.manifest.executables {
					if _, ok := pinned_executable(admitted, path); !ok {binary_ok = false}
				}
				required, _ := px.required_tier(nil, false)
				refusal = px.decide_launch(launch_facts(admitted, required, binary_ok))
			}
			if refusal != .None {
				say(s, "skipping plugin ", record.id, ": ", px.launch_refusal_text(refusal))
				continue
			}
			for command in admitted.manifest.commands {
				name, clone_error := strings.clone(command.name)
				if clone_error != nil || len(name) != len(command.name) {return fail(s, LOOKUP_FAILED)}
				if _, append_error := append(&names, name); append_error != nil {return fail(s, LOOKUP_FAILED)}
			}
		}
	}
	slice.sort(names[:])
	for name, i in names {
		if i > 0 && names[i - 1] == name {continue}
		strings.write_string(&s.out, name)
		strings.write_byte(&s.out, '\n')
	}
	return EXIT_OK
}

// The enabled declarations of one command: the first, owned, and their number.
@(private)
Declaring :: struct {
	chosen: Admitted,
	count:  int,
}

// False when a match could not be collected; out is then released.
@(private)
declaring_commands :: proc(s: ^Session, stores: []Store, name: string, out: ^Declaring) -> bool {
	out^ = {}
	for &store in stores {
		for &record in store.document.records {
			if !record.enabled {continue}
			admitted, parsed, lost := admit(&store, &record, s.env.fault)
			if lost {
				// It could be the second declaration.
				release_manifest(s.env.fault, &out.chosen.manifest)
				out^ = {}
				return false
			}
			if !parsed {
				say(s, "skipping plugin ", record.id, ": ", px.launch_refusal_text(.Manifest_Drift))
				continue
			}
			_, declared := px.find_command(&admitted.manifest, name)
			if !declared {
				release_manifest(s.env.fault, &admitted.manifest)
				continue
			}
			if !collected(s.env.fault) {
				release_manifest(s.env.fault, &admitted.manifest)
				release_manifest(s.env.fault, &out.chosen.manifest)
				out^ = {}
				return false
			}
			if out.count == 0 {
				out.chosen = admitted
			} else {
				release_manifest(s.env.fault, &admitted.manifest)
			}
			out.count += 1
		}
	}
	return true
}

@(private)
final_args :: proc(command: px.Command, trailing: []string) -> []string {
	out := slice.concatenate([][]string{command.args, trailing})
	return out
}

// The one catalog release that declares the command, installed only when the
// signed command already passes policy. chosen starts empty and receives the
// first declaring offer; the caller releases it after its last look at the
// signed command, whatever the code.
@(private)
auto_install_command :: proc(
	s: ^Session,
	r: ^px.Plugin_Request,
	config: Config,
	catalog: Catalog,
	home_root: string,
	chosen: ^Offer,
) -> int {
	index, unfetched := fetch_index(s, catalog)
	if unfetched != "" {return fail(s, unfetched)}
	list_allocator := s.env.fault != nil ? s.env.fault.catalog_names : runtime.Allocator{}
	names, listed := px.release_names(index, context.allocator, list_allocator)
	switch listed {
	case .Invalid:
		return fail(s, px.release_error_text(.Invalid))
	case .Lost:
		// A name that was not kept could be the second match.
		return fail(s, LOOKUP_FAILED)
	case .Listed:
	}
	matches := 0
	for id in names {
		offer, problem, lost := offer_of(index, id, catalog, s.env.fault)
		// A candidate that was not read could be the second match.
		if lost {return fail(s, problem)}
		if problem != "" {continue}
		if _, declared := px.find_command(&offer.manifest, r.name); declared {
			matches += 1
			if matches == 1 {
				chosen^ = offer
				continue
			}
		}
		destroy_offer(&offer, s.env.fault)
	}
	if matches == 0 {return usage(s, "plugin command not found")}
	if matches > 1 {return fail(s, px.launch_refusal_text(.Ambiguous))}
	command, _ := px.find_command(&chosen.manifest, r.name)
	if !px.command_allowed(command^, final_args(command^, r.trailing), config.denials) {
		return fail(s, px.launch_refusal_text(.Denied))
	}
	if len(command.host_scopes) > 0 {return fail(s, "plugin command requires host scopes")}
	if px.has_hooks(&chosen.manifest) {return fail(s, "run noko plugin download ", chosen.manifest.id)}
	return materialize(s, chosen, home_root, home_root)
}

@(private)
plugin_exec :: proc(s: ^Session, r: ^px.Plugin_Request, config: Config, home_root, work_root: string) -> int {
	if !r.list && px.command_denied_by_name(r.name, config.denials) {
		return fail(s, px.launch_refusal_text(.Denied))
	}
	cwd := ""
	if r.grant != .None {
		current, found := canonical(s.env.cwd)
		home, has_home := canonical(s.env.home)
		if !found || !has_home {return fail(s, "grant_denied: unreadable directory")}
		project := join(current, ".noko/plugins")
		if !exists(project) {project = ""}
		executable, has_executable := canonical(s.env.executable)
		if !has_executable {return fail(s, "grant_denied: unknown executable")}
		parent := executable[:strings.last_index_byte(executable, '/')]
		if px.protected_cwd(current, home, home_root, project, parent) {
			return fail(s, "grant_denied: protected cwd ", current)
		}
		cwd = current
	}
	set: Store_Set
	if looked := load_stores(home_root, work_root, &set, s.env.fault); looked != .Ok {return fail(s, lookup_text(looked))}
	if r.list {return list_commands(s, stores_of(&set))}

	found: Declaring
	if !declaring_commands(s, stores_of(&set), r.name, &found) {return fail(s, LOOKUP_FAILED)}
	defer release_manifest(s.env.fault, &found.chosen.manifest)
	// signed borrows the offer, which lives until the command was compared.
	offer: Offer
	defer destroy_offer(&offer, s.env.fault)
	signed: Maybe(px.Command)
	if found.count == 0 {
		catalog, allowed := may_acquire(config, r.offline)
		if !allowed {return usage(s, "plugin command not found")}
		code := auto_install_command(s, r, config, catalog, home_root, &offer)
		if code != EXIT_OK {return code}
		promised, _ := px.find_command(&offer.manifest, r.name)
		signed = promised^
		reached(s.env.fault, .Published)
		if looked := load_stores(home_root, work_root, &set, s.env.fault); looked != .Ok {return fail(s, lookup_text(looked))}
		if !declaring_commands(s, stores_of(&set), r.name, &found) {return fail(s, LOOKUP_FAILED)}
		if found.count == 0 {return usage(s, "plugin command not found")}
	}
	chosen := found.chosen
	command, _ := px.find_command(&chosen.manifest, r.name)
	if want, installed := signed.?; installed && !px.same_command(want, command^) {
		return fail(s, "installed command differs from signed command")
	}
	required, known := px.required_tier(command.host_scopes, command.cwd_write)
	if !known {return fail(s, "invalid plugin host scopes")}
	data, binary_ok := pinned_executable(chosen, command.executable)
	args := final_args(command^, r.trailing)
	facts := launch_facts(chosen, required, binary_ok)
	facts.ambiguous = found.count > 1
	facts.denied = !px.command_allowed(command^, args, config.denials)
	if refusal := px.decide_launch(facts); refusal != .None {return fail(s, px.launch_refusal_text(refusal))}
	if command.stdin == .Tty {return fail(s, "plugin command tty mode is not supported")}
	if r.grant == .Write && !command.cwd_write {return fail(s, "plugin command does not declare write access")}
	if cwd == "" {cwd = chosen.record.root_path}
	return launch(s, chosen, data, args, cwd, command.stdin == .Stream, "plugin command")
}

@(private)
plugin_request :: proc(s: ^Session, argv: []string) -> int {
	request := new(px.Plugin_Request)
	if !px.parse_plugin(argv, request) {return usage(s, PLUGIN_USAGE)}
	work := request.work_dir == "" ? s.env.cwd : absolute(s.env.cwd, request.work_dir)
	home_root, work_root, resolved := resolve_roots(s, work)
	if !resolved {return fail(s, "invalid plugin directory")}
	set: Store_Set
	if request.op == .Download {
		if looked := load_stores(home_root, work_root, &set, s.env.fault); looked != .Ok {return fail(s, lookup_text(looked))}
		if registered(stores_of(&set), request.plugin) {return fail(s, px.acquire_refusal_text(.Installed))}
	}
	stores := stores_of(&set)
	config, problem := load_config(s.env, work)
	if problem != "" {return fail(s, problem)}
	switch request.op {
	case .Download:
		catalog, configured := config.catalog.?
		if !configured {return fail(s, "plugin catalog endpoint is not configured")}
		target := request.scope == .Project ? work_root : home_root
		return acquire(s, request.plugin, catalog, stores, target, home_root, request.dry_run)
	case .Action:
		return plugin_action(s, request, config, home_root, work_root)
	case .Exec:
		return plugin_exec(s, request, config, home_root, work_root)
	}
	return usage(s, PLUGIN_USAGE)
}

@(private)
operate :: proc(
	argv: []string,
	env: Env,
	allocator: runtime.Allocator,
	body: proc(s: ^Session, argv: []string) -> int,
) -> Result {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return Result{code = EXIT_FAILURE, diagnostic = strings.clone("out of memory\n", allocator), allocator = allocator}
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	session := Session{env = env}
	session.out = strings.builder_make()
	session.diag = strings.builder_make()
	code := body(&session, argv)
	return Result {
		code = code,
		out = strings.clone(strings.to_string(session.out), allocator),
		diagnostic = strings.clone(strings.to_string(session.diag), allocator),
		allocator = allocator,
	}
}

// argv follows `node install`.
run_node_install :: proc(argv: []string, env: Env, allocator := context.allocator) -> Result {
	return operate(argv, env, allocator, node_install)
}

// argv starts at download, action or exec.
run_plugin :: proc(argv: []string, env: Env, allocator := context.allocator) -> Result {
	return operate(argv, env, allocator, plugin_request)
}
