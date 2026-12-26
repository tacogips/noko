#+test
#+build darwin
package pluginexec_local

// The commands over an install cut around its tree, evidence, index and serial,
// restarted twice in either scope; over a user store replaced by a link between
// two commands; and over a writer that publishes in the other scope meanwhile.

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
SERIAL :: 5

@(private = "file")
Catalog_World :: struct {
	w:                 World,
	home_root, store:  string, // the user store and the one of the scope
	remote, older:     []u8, // indexes: remote at SERIAL, extra one below it
	higher:            []u8, // extra above SERIAL
	remote_tar, extra: []u8,
	scope:             string,
}

@(private = "file")
open_catalog :: proc(t: ^testing.T, scope: string) -> (out: Catalog_World, ready: bool) {
	out.w = make_world(t) or_return
	out.scope = scope
	publisher: Publisher
	if !publisher_make(t, &publisher) || !write_config(t, out.w, &publisher) {return}
	remote, extra := Package{"remote", "fetch"}, Package{"extra", "other"}
	out.remote = signed_index(&publisher, {remote}, serial = SERIAL)
	out.older = signed_index(&publisher, {extra}, serial = SERIAL - 1)
	out.higher = signed_index(&publisher, {extra}, serial = SERIAL + 4)
	out.remote_tar = release_archive(package_manifest(remote))
	out.extra = release_archive(package_manifest(extra))
	rooted, placed: bool
	out.home_root, rooted = store_root(out.w.env.home)
	out.store, placed = store_root(scope == "user" ? out.w.env.home : out.w.env.cwd)
	return out, testing.expect(t, rooted && placed)
}

@(private = "file")
Command :: struct {
	code:      int,
	out, said: string,
}

@(private = "file")
download :: proc(c: ^Catalog_World, faults: ^Faults, index, archive: []u8, id := "remote", dry_run := false) -> Command {
	faults.catalog_index, faults.catalog_archive = index, archive
	argv := make([dynamic]string)
	append(&argv, "download", id, "--scope", c.scope)
	if dry_run {append(&argv, "--dry-run")}
	result := run_plugin(argv[:], fixture_env(c.w, faults), context.temp_allocator)
	return {result.code, result.out, result.diagnostic}
}

// The names of the pending intents and the serial file, as they are.
@(private = "file")
pending_state :: proc(c: ^Catalog_World) -> string {
	b := strings.builder_make()
	names, _ := entry_names(join(c.home_root, INTENTS_DIR))
	for name in names {
		if strings.has_prefix(name, ".") {continue}
		data, _, _ := read_file(join(c.home_root, INTENTS_DIR, name), 1 << 20)
		strings.write_string(&b, name)
		strings.write_string(&b, string(data))
	}
	data, _, status := read_file(join(c.home_root, SERIALS_NAME), 1 << 20)
	if status == .Ok {strings.write_string(&b, string(data))}
	return strings.to_string(b)
}

@(private = "file")
Cut_Point :: enum u8 {
	Tree_Write,
	Tree_Sync,
	Evidence,
	Index_Rename,
	Index_Sync,
	Serial_Rename,
	Serial_Sync,
}

@(private = "file")
cut_faults :: proc(point: Cut_Point) -> Faults {
	switch point {
	case .Tree_Write: return {stage_write = true, disposal = true}
	case .Tree_Sync: return {tree_sync = true}
	case .Evidence: return {sidecar_stage = .Sync, disposal = true}
	case .Index_Rename: return {index_rename = true, disposal = true}
	case .Index_Sync: return {index_sync = true}
	case .Serial_Rename: return {serial_rename = true}
	case .Serial_Sync: return {serial_sync = true}
	}
	return {}
}

@(private = "file")
cut_then_restart :: proc(t: ^testing.T, scope: string, point: Cut_Point) -> bool {
	c, ready := open_catalog(t, scope)
	defer remove_world(c.w)
	if !ready {return false}
	published := point == .Index_Sync || point == .Serial_Rename || point == .Serial_Sync
	broken := cut_faults(point)
	first := download(&c, &broken, c.remote, c.remote_tar)
	if !testing.expectf(t, first.code == EXIT_FAILURE, "%s %v: %d %s", scope, point, first.code, first.said) {return false}
	left := pending_state(&c)
	if !testing.expectf(t, strings.contains(left, INTENT_SUFFIX), "%s %v left no intent", scope, point) {return false}

	// A dry run judges what is pending and changes nothing.
	looking: Faults
	dry := download(&c, &looking, c.remote, c.remote_tar, dry_run = true)
	testing.expectf(t, dry.code == (EXIT_FAILURE if published else EXIT_OK), "%s %v: %s", scope, point, dry.said)
	testing.expect_value(t, pending_state(&c), left)
	if published {
		// The published serial already counts, though no run has recorded it.
		older := download(&c, &looking, c.older, c.extra, "extra", true)
		testing.expectf(t, older.code == EXIT_FAILURE && strings.contains(older.said, "older than the last accepted serial"), "%s %v: %s", scope, point, older.said)
		testing.expect_value(t, pending_state(&c), left)
	}

	// The first restart installs only when nothing was published.
	healthy: Faults
	again := download(&c, &healthy, c.remote, c.remote_tar)
	if published {
		testing.expectf(t, again.code == EXIT_FAILURE && strings.contains(again.said, "already installed"), "%s %v: %s", scope, point, again.said)
		testing.expect_value(t, healthy.archive_fetches, 0)
	} else {
		testing.expectf(t, again.code == EXIT_OK, "%s %v: %s", scope, point, again.said)
	}
	settled := pending_state(&c)
	testing.expect_value(t, settled, `{"local":5}`)
	// The second changes nothing.
	third := download(&c, &healthy, c.remote, c.remote_tar)
	testing.expectf(t, third.code == EXIT_FAILURE && strings.contains(third.said, "already installed"), "%s %v: %s", scope, point, third.said)
	testing.expect_value(t, pending_state(&c), settled)
	older := download(&c, &healthy, c.older, c.extra, "extra")
	testing.expectf(t, older.code == EXIT_FAILURE && strings.contains(older.said, "older than the last accepted serial"), "%s %v: %s", scope, point, older.said)
	testing.expect(t, !exists(join(c.store, "installed", "extra")))
	// A receipt grants no trust: only a user install has a sidecar.
	return testing.expect_value(t, exists(join(c.home_root, "verified-releases", "remote.json")), scope == "user")
}

@(test)
a_cut_acquisition_is_reconciled_before_the_next_decides :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	for scope in ([2]string{"user", "project"}) {
		for point in Cut_Point {
			if !cut_then_restart(t, scope, point) {return}
		}
	}

	// Another writer acquires between the cut and the retry: the retry is then
	// older and installs nothing.
	between, ready := open_catalog(t, "user")
	defer remove_world(between.w)
	if !ready {return}
	broken := cut_faults(.Tree_Sync)
	_ = download(&between, &broken, between.remote, between.remote_tar)
	healthy: Faults
	other := download(&between, &healthy, between.higher, between.extra, "extra")
	if !testing.expectf(t, other.code == EXIT_OK, "%s", other.said) {return}
	retry := download(&between, &healthy, between.remote, between.remote_tar)
	testing.expectf(t, retry.code == EXIT_FAILURE && strings.contains(retry.said, "older than the last accepted serial"), "%s", retry.said)
	testing.expect_value(t, pending_state(&between), `{"local":9}`)

	// Evidence that is gone leaves the install unresolved: the registry admits
	// nothing more, and nothing is removed or rewritten.
	for scope in ([2]string{"user", "project"}) {
		unresolved, opened := open_catalog(t, scope)
		defer remove_world(unresolved.w)
		if !opened {return}
		cut := cut_faults(.Serial_Rename)
		_ = download(&unresolved, &cut, unresolved.remote, unresolved.remote_tar)
		folder := scope == "user" ? "verified-releases" : RECEIPTS_DIR
		names, listed := entry_names(join(unresolved.home_root, folder))
		if !testing.expect(t, listed) {return}
		for name in names {
			if strings.has_suffix(name, ".json") {_ = remove_tree(join(unresolved.home_root, folder, name))}
		}
		left := pending_state(&unresolved)
		refused: Faults
		next := download(&unresolved, &refused, unresolved.higher, unresolved.extra, "extra")
		testing.expectf(t, next.code == EXIT_FAILURE && strings.contains(next.said, UNRESOLVED_INSTALL), "%s: %s", scope, next.said)
		testing.expect_value(t, refused.archive_fetches, 0)
		testing.expect_value(t, pending_state(&unresolved), left)
	}
}

// What a store holds, read from its own folder: its names, its index and serial,
// every intent and every receipt, each with the status of the read.
@(private = "file")
held_by :: proc(root: string) -> string {
	b := strings.builder_make()
	file :: proc(b: ^strings.Builder, root, name: string) {
		data, mode, status := read_file(join(root, name), 1 << 20)
		fmt.sbprintf(b, "%s %v %o %s\n", name, status, mode, string(data))
	}
	for folder in ([3]string{"", INTENTS_DIR, RECEIPTS_DIR}) {
		path := root if folder == "" else join(root, folder)
		names, listed := entry_names(path)
		fmt.sbprintf(&b, "%s %v %v\n", folder, listed, names)
		if folder == "" {continue}
		for name in names {
			if !strings.has_prefix(name, ".") {file(&b, path, name)}
		}
	}
	file(&b, root, INDEX_NAME)
	file(&b, root, SERIALS_NAME)
	return strings.to_string(b)
}

// A project install cut at the serial rename, and the user store moved aside
// with a link left in its place before the next command.
@(test)
a_user_store_replaced_by_a_link_is_not_followed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	c, ready := open_catalog(t, "project")
	defer remove_world(c.w)
	if !ready {return}
	broken := cut_faults(.Serial_Rename)
	first := download(&c, &broken, c.remote, c.remote_tar)
	if !testing.expectf(t, first.code == EXIT_FAILURE, "%s", first.said) {return}
	// The record, its receipt, the intent and no serial yet.
	left := pending_state(&c)
	testing.expect(t, strings.contains(left, INTENT_SUFFIX) && !exists(join(c.home_root, SERIALS_NAME)))
	receipts, listed := entry_names(join(c.home_root, RECEIPTS_DIR))
	testing.expect(t, listed && len(receipts) == 1)
	testing.expect(t, exists(join(c.store, "installed", "remote")) && exists(join(c.store, INDEX_NAME)))

	moved := strings.concatenate({c.home_root, ".moved"})
	if !testing.expect(t, posix.rename(cstr(c.home_root), cstr(moved)) == 0 && posix.symlink(cstr(moved), cstr(c.home_root)) == .OK) {return}
	before := held_by(moved)
	looking: Faults
	again := download(&c, &looking, c.remote, c.remote_tar)
	testing.expectf(t, again.code == EXIT_FAILURE, "%s", again.said)
	testing.expect_value(t, held_by(moved), before)
	// Another plugin is not acquired through the link either.
	for dry_run in ([2]bool{true, false}) {
		other := download(&c, &looking, c.higher, c.extra, "extra", dry_run)
		testing.expectf(t, other.code == EXIT_FAILURE && strings.contains(other.said, UNCHECKED_INSTALLS), "%s", other.said)
		testing.expect_value(t, held_by(moved), before)
	}
	testing.expect_value(t, looking.archive_fetches, 0)
	testing.expect(t, !exists(join(c.store, "installed", "extra")))

	if !testing.expect(t, posix.unlink(cstr(c.home_root)) == .OK && posix.rename(cstr(moved), cstr(c.home_root)) == 0) {return}
	healthy: Faults
	for _ in 0 ..< 2 {
		retry := download(&c, &healthy, c.remote, c.remote_tar)
		testing.expectf(t, retry.code == EXIT_FAILURE && strings.contains(retry.said, "already installed"), "%s", retry.said)
		testing.expect_value(t, pending_state(&c), `{"local":5}`)
	}
	testing.expect_value(t, healthy.archive_fetches, 0)

	// A folder that is not there holds nothing and is not made.
	absent := join(c.w.root, "nowhere", ".noko", "plugins")
	session := Session{env = {fault = &healthy}, out = strings.builder_make(), diag = strings.builder_make()}
	report, ok := recover_serials(&session, absent)
	testing.expect(t, ok && report == {})
	testing.expect(t, !exists(join(c.w.root, "nowhere")))
	// A link on the way is a failed descent and not a missing folder.
	linked := join(c.w.root, "linked")
	if !testing.expect(t, posix.symlink(cstr(c.w.env.home), cstr(linked)) == .OK) {return}
	report, ok = recover_serials(&session, join(linked, ".noko", "plugins"))
	testing.expect(t, !ok)
}

// The other command of a pair, run while the first holds no lock.
@(private = "file")
Other_Writer :: struct {
	c:              ^Catalog_World,
	scope, id:      string,
	index, archive: []u8,
	hits:           int,
	result:         Command,
	settled:        string, // what is pending once it is done
}

@(private = "file")
publish_elsewhere :: proc(data: rawptr, point: Install_Point) {
	x := (^Other_Writer)(data)
	if point != .Before_Transaction {return}
	// What is kept here outlives the operation that called.
	context.allocator = context.temp_allocator
	x.hits += 1
	other := x.c^
	other.scope = x.scope
	faults: Faults
	x.result = download(&other, &faults, x.index, x.archive, x.id)
	x.settled = pending_state(x.c)
}

// Records named id and installed trees of it in both stores.
@(private = "file")
copies :: proc(c: ^Catalog_World, id: string) -> (records, trees: int) {
	project, _ := store_root(c.w.env.cwd)
	for root in ([2]string{c.home_root, project}) {
		store, loaded := load_store(root)
		if loaded && store.present {
			if _, found := find_record(&store, id); found {records += 1}
		}
		if exists(join(root, "installed", id)) {trees += 1}
	}
	return
}

@(test)
a_publication_in_the_other_scope_is_seen_before_this_one :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	for scope in ([2]string{"user", "project"}) {
		peer := "project" if scope == "user" else "user"
		// The same release, and then another plugin with a higher serial.
		for same in ([2]bool{true, false}) {
			c, ready := open_catalog(t, scope)
			defer remove_world(c.w)
			if !ready {return}
			x := Other_Writer{c = &c, scope = peer, id = "remote", index = c.remote, archive = c.remote_tar}
			if !same {x.id, x.index, x.archive = "extra", c.higher, c.extra}
			faults := Faults{at = publish_elsewhere, data = &x}
			first := download(&c, &faults, c.remote, c.remote_tar)
			testing.expect_value(t, x.hits, 1)
			if !testing.expectf(t, x.result.code == EXIT_OK, "%s", x.result.said) {return}
			want := "already installed" if same else "older than the last accepted serial"
			testing.expectf(t, first.code == EXIT_FAILURE && strings.contains(first.said, want), "%s same %v: %d %s", scope, same, first.code, first.said)
			testing.expect_value(t, x.settled, `{"local":5}` if same else `{"local":9}`)
			testing.expect_value(t, pending_state(&c), x.settled)
			records, trees := copies(&c, "remote")
			testing.expect_value(t, records, 1 if same else 0)
			testing.expect_value(t, trees, 1 if same else 0)
			if !same {continue}
			// A retry changes neither the serial nor the evidence.
			evidence := held_by(c.home_root)
			healthy: Faults
			retry := download(&c, &healthy, c.remote, c.remote_tar)
			testing.expectf(t, retry.code == EXIT_FAILURE && strings.contains(retry.said, "already installed"), "%s", retry.said)
			testing.expect_value(t, held_by(c.home_root), evidence)
		}
	}

	// HOME as the working directory has one store, which is locked once.
	equal, opened := open_catalog(t, "project")
	defer remove_world(equal.w)
	if !opened {return}
	equal.w.env.cwd = equal.w.env.home
	healthy: Faults
	result := download(&equal, &healthy, equal.remote, equal.remote_tar)
	testing.expectf(t, result.code == EXIT_OK, "%s", result.said)

	// A scope that has no store is not made to be looked into.
	missing, made := open_catalog(t, "user")
	defer remove_world(missing.w)
	if !made {return}
	alone := download(&missing, &healthy, missing.remote, missing.remote_tar)
	testing.expectf(t, alone.code == EXIT_OK, "%s", alone.said)
	testing.expect(t, !exists(join(missing.w.env.cwd, ".noko")))
}

// A source plugin of the given identifier in the project of this world.
@(private = "file")
install_source :: proc(t: ^testing.T, c: ^Catalog_World, id: string) -> (Command, bool) {
	source := join(c.w.root, strings.concatenate({"source-", id}))
	manifest, _ := strings.replace(MANIFEST, `id = "demo"`, strings.concatenate({`id = "`, id, `"`}), 1)
	if !exists(source) {
		if !testing.expect(t, private_dir(source)) {return {}, false}
		if !testing.expect(t, create_file(join(source, "noko-plugin.toml"), transmute([]u8)manifest, 0o600)) {return {}, false}
		if !testing.expect(t, create_file(join(source, "run.sh"), transmute([]u8)string("#!/bin/sh\nexit 7\n"), 0o700)) {return {}, false}
	}
	result := run_node_install({id, "--source", source, "--scope", "project"}, c.w.env, context.temp_allocator)
	return {result.code, result.out, result.diagnostic}, true
}

// A project install cut at the serial rename, and the project moved aside
// before a source install of another plugin.
@(private = "file")
moved_project :: proc(t: ^testing.T, captured: bool) -> bool {
	c, ready := open_catalog(t, "project")
	defer remove_world(c.w)
	if !ready {return false}
	// A project without a pending install is made as before.
	fresh, ran := install_source(t, &c, "first")
	if !ran || !testing.expectf(t, fresh.code == EXIT_OK, "%s", fresh.said) {return false}

	broken := cut_faults(.Serial_Rename)
	first := download(&c, &broken, c.remote, c.remote_tar)
	if !testing.expectf(t, first.code == EXIT_FAILURE, "%s", first.said) {return false}
	intents, listed := entry_names(join(c.home_root, INTENTS_DIR))
	leaf := ""
	for name in intents {
		if strings.has_suffix(name, INTENT_SUFFIX) {leaf = name}
	}
	if !testing.expect(t, listed && leaf != "") {return false}
	if captured {
		from := join(c.home_root, INTENTS_DIR, leaf)
		to := join(c.home_root, INTENTS_DIR, strings.concatenate({leaf[:len(leaf) - len(INTENT_SUFFIX)], CAPTURE_SUFFIX}))
		if !testing.expect(t, posix.rename(cstr(from), cstr(to)) == 0) {return false}
	}

	project := join(c.w.env.cwd, ".noko")
	aside := join(c.w.root, "aside")
	if !testing.expect(t, posix.rename(cstr(project), cstr(aside)) == 0) {return false}
	before := held_by(c.home_root)
	other, again := install_source(t, &c, "other")
	if !again {return false}
	testing.expectf(t, other.code == EXIT_FAILURE && strings.contains(other.said, UNRESOLVED_INSTALL) && strings.contains(other.said, INTENTS_DIR), "captured %v: %d %s", captured, other.code, other.said)
	testing.expect_value(t, held_by(c.home_root), before)
	if !testing.expect(t, !exists(project), "a replacement project was made") {return false}

	if !testing.expect(t, posix.rename(cstr(aside), cstr(project)) == 0) {return false}
	healthy: Faults
	advanced := download(&c, &healthy, c.remote, c.remote_tar)
	testing.expectf(t, advanced.code == EXIT_FAILURE && strings.contains(advanced.said, "already installed"), "captured %v: %s", captured, advanced.said)
	testing.expect_value(t, pending_state(&c), `{"local":5}`)
	for _ in 0 ..< 2 {
		older := download(&c, &healthy, c.older, c.extra, "extra")
		testing.expectf(t, older.code == EXIT_FAILURE && strings.contains(older.said, "older than the last accepted serial"), "%s", older.said)
		testing.expect_value(t, pending_state(&c), `{"local":5}`)
	}
	return true
}

@(test)
a_missing_project_with_a_pending_install_is_not_made :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	for captured in ([2]bool{false, true}) {
		if !moved_project(t, captured) {return}
	}

	// In a store that is still there, a publication that never happened is
	// abandoned by the next install, as before.
	c, ready := open_catalog(t, "project")
	defer remove_world(c.w)
	if !ready {return}
	broken := cut_faults(.Index_Rename)
	_ = download(&c, &broken, c.remote, c.remote_tar)
	testing.expect(t, strings.contains(pending_state(&c), INTENT_SUFFIX))
	other, ran := install_source(t, &c, "other")
	if !ran || !testing.expectf(t, other.code == EXIT_OK, "%s", other.said) {return}
	testing.expect_value(t, pending_state(&c), "")

	// An intent that cannot be judged may name the project that is not there.
	unread, made := open_catalog(t, "project")
	defer remove_world(unread.w)
	if !made {return}
	first, seeded := install_source(t, &unread, "first")
	if !seeded || !testing.expectf(t, first.code == EXIT_OK, "%s", first.said) {return}
	if !testing.expect(t, posix.rename(cstr(join(unread.w.env.cwd, ".noko")), cstr(join(unread.w.root, "aside"))) == 0) {return}
	folder := join(unread.home_root, INTENTS_DIR)
	if !testing.expect(t, private_dir(folder)) {return}
	damaged := join(folder, "damaged.intent")
	if !testing.expect(t, create_file(damaged, transmute([]u8)string("not an intent"), 0o600)) {return}
	refused, tried := install_source(t, &unread, "other")
	if !tried {return}
	testing.expectf(t, refused.code == EXIT_FAILURE && strings.contains(refused.said, damaged), "%s", refused.said)
	testing.expect(t, !exists(join(unread.w.env.cwd, ".noko")))
	text, _, status := read_file(damaged, 1 << 10)
	testing.expect(t, status == .Ok && string(text) == "not an intent")
}
