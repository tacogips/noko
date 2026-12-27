#+test
#+build darwin
package pluginexec_local

import "base:runtime"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import px ".."
import reg "../../pluginregistry"

@(private)
World :: struct {
	root: string,
	env:  Env,
}

@(private)
MANIFEST :: "id = \"demo\"\nname = \"Demo\"\nversion = \"1.0.0\"\n[[commands]]\nname = \"hello\"\nexecutable = \"run.sh\"\nstdin = \"stream\"\n"

// root/relative, or false. An empty, escaping or cut path never reaches a
// filesystem call. lifetime: the path lives in allocator.
@(private)
within :: proc(root, relative: string, allocator := context.temp_allocator) -> (string, bool) {
	if len(root) < 2 || root[0] != '/' || relative == "" || relative[0] == '/' {return "", false}
	if strings.index_byte(root, 0) >= 0 || strings.index_byte(relative, 0) >= 0 {return "", false}
	rest := relative
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." {return "", false}
	}
	path, error := strings.concatenate({root, "/", relative}, allocator)
	if error != nil || len(path) != len(root) + 1 + len(relative) || len(path) >= posix.PATH_MAX {return "", false}
	return path, true
}

// Fill the directory this test claimed. A C path that cannot be allocated is
// nil, which the system refuses, so no helper here acts on another path.
@(private = "file")
populate_world :: proc(claimed: string, allocator: runtime.Allocator, trace: ^Setup_Trace) -> (w: World, problem: string) {
	context.allocator = allocator
	root, resolved := canonical(claimed, trace)
	if !resolved || len(root) < 2 || root[0] != '/' {return {}, "the private directory has no canonical path"}
	names := [3]string{"home", "work", "source"}
	directories: [3]string
	for name, i in names {
		path, placed := within(root, name, allocator)
		if !placed || !private_dir(path, trace) {return {}, "a world directory is missing"}
		directories[i] = path
	}
	manifest, placed := within(root, "source/noko-plugin.toml", allocator)
	if !placed || !create_file(manifest, transmute([]u8)string(MANIFEST), 0o600, trace = trace) {return {}, "the source manifest is missing"}
	program, named := within(root, "source/run.sh", allocator)
	script := "#!/bin/sh\nexit 7\n"
	if !named || !create_file(program, transmute([]u8)script, 0o700, trace = trace) {return {}, "the source program is missing"}
	faults, error := new(Faults, allocator)
	if error != nil {return {}, "out of memory"}
	faults.in_memory = true
	return {root, {home = directories[0], cwd = directories[1], executable = "/usr/bin/true", fault = faults}}, ""
}

// A private world below base. problem is empty only when every directory and
// file exists; otherwise nothing of it stays. lifetime: the world lives in
// allocator.
@(private = "file")
build_world :: proc(base: string, allocator: runtime.Allocator, trace: ^Setup_Trace = nil) -> (w: World, problem: string) {
	context.allocator = context.temp_allocator
	SUFFIX :: "/pluginexec.XXXXXXXX"
	template: [posix.PATH_MAX]u8
	if base == "" || base[0] != '/' || strings.index_byte(base, 0) >= 0 || len(base) + len(SUFFIX) >= len(template) {
		return {}, "the scratch base is unusable"
	}
	copy(template[:], base)
	copy(template[len(base):], SUFFIX)
	claim := setup_attempt(trace, .Claim, string(template[:len(base) + len(SUFFIX)]))
	got := posix.mkdtemp(raw_data(template[:]))
	setup_result(claim, got == nil ? -1 : 0)
	if got == nil {return {}, "no private directory"}
	// lifetime: claimed points into template and is only used in this frame.
	claimed := string(cstring(raw_data(template[:])))
	if trace != nil {trace.claimed_len = copy(trace.claimed[:], claimed)}
	w, problem = populate_world(claimed, allocator, trace)
	if problem != "" {
		cleanup := setup_attempt(trace, .Cleanup, claimed)
		removed := remove_tree(claimed)
		setup_result(cleanup, removed ? 0 : -1)
		if !removed {return {}, "a partial world was left behind"}
	}
	return
}

@(private)
make_world :: proc(t: ^testing.T) -> (World, bool) {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	w, problem := build_world(base, context.temp_allocator)
	return w, testing.expect(t, problem == "", problem)
}

// Only a root that make_world claimed is removed.
@(private)
remove_world :: proc(w: World) {
	context.allocator = context.temp_allocator
	if w.root == "" {return}
	_ = remove_tree(w.root)
}

// Every fixture operation is served from memory or refused before transport.
@(private)
fixture_env :: proc(w: World, faults: ^Faults) -> Env {
	faults.in_memory = true
	env := w.env
	env.fault = faults
	return env
}

@(private = "file")
expect :: proc(t: ^testing.T, result: Result, code: int, text: string) -> bool {
	r := result
	defer destroy_result(&r)
	coded := testing.expect_value(t, r.code, code)
	said := testing.expect(t, strings.contains(r.out, text) || strings.contains(r.diagnostic, text), r.diagnostic)
	return coded && said
}

@(private)
installed :: proc(t: ^testing.T, w: World) -> bool {
	source, placed := within(w.root, "source")
	if !testing.expect(t, placed) {return false}
	return expect(t, run_node_install({"demo", "--source", source}, w.env), EXIT_OK, "")
}

@(test)
install_lists_launches_and_refuses_duplicates :: proc(t: ^testing.T) {
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !installed(t, w) {return}
	expect(t, run_plugin({"exec", "--list"}, w.env), EXIT_OK, "hello\n")
	expect(t, run_plugin({"exec", "hello"}, w.env), 7, "")
	source := strings.concatenate({w.root, "/source"}, context.temp_allocator)
	expect(t, run_node_install({"demo", "--source", source}, w.env), EXIT_FAILURE, "already installed")
	expect(t, run_plugin({"exec", "absent"}, w.env), EXIT_USAGE, "plugin command not found")
}

@(test)
drifted_executable_is_refused_before_launch :: proc(t: ^testing.T) {
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !installed(t, w) {return}
	context.allocator = context.temp_allocator
	path, placed := within(w.env.home, ".noko/plugins/installed/demo/run.sh")
	if !testing.expect(t, placed && posix.unlink(cstr(path)) == .OK) {return}
	changed := "#!/bin/sh\nexit 0\n"
	if !testing.expect(t, create_file(path, transmute([]u8)changed, 0o700)) {return}
	expect(t, run_plugin({"exec", "hello"}, w.env, context.temp_allocator), EXIT_FAILURE, "executable changed")
}

@(test)
project_catalog_and_unconfigured_download_refuse :: proc(t: ^testing.T) {
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	expect(t, run_plugin({"download", "demo"}, w.env), EXIT_FAILURE, "endpoint is not configured")
	context.allocator = context.temp_allocator
	directory, placed := within(w.env.cwd, ".noko")
	if !testing.expect(t, placed && private_dir(directory)) {return}
	config := "[plugin.catalog]\nregistry_id = \"local\"\n"
	path, named := within(w.env.cwd, ".noko/config.toml")
	if !testing.expect(t, named && create_file(path, transmute([]u8)config, 0o600)) {return}
	expect(t, run_plugin({"download", "demo"}, w.env, context.temp_allocator), EXIT_FAILURE, "user-only")
	lost_configuration_runs_nothing(t)
}

// Refuse every allocation the configuration is read with, one at a time, in a
// denial over both layers and in an enrollment that would fetch.
@(private = "file")
lost_configuration_runs_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	publisher: Publisher
	if !publisher_make(t, &publisher) || !installed(t, w) {return}
	directory, placed := within(w.env.cwd, ".noko")
	path, named := within(w.env.cwd, ".noko/config.toml")
	if !testing.expect(t, placed && named && private_dir(directory)) {return}
	layer :: proc(t: ^testing.T, path, text: string) -> bool {
		_ = posix.unlink(cstr(path))
		return testing.expect(t, create_file(path, transmute([]u8)text, 0o600))
	}

	Row :: struct {
		denied, command: string,
		fetches:         int, // of the healthy run
		says:            string,
	}
	for row in ([2]Row {
		{"hello", "hello", 0, px.launch_refusal_text(.Denied)},
		{"", "absent", 1, "refused by the test"},
	}) {
		if !write_config(t, w, &publisher, row.denied) {return}
		if !layer(t, path, "[plugin.exec]\ndenied_commands = [\"hello\", \"other\"]\n" if row.denied != "" else "[plugin.exec]\ndenied_commands = [\"other\"]\n") {return}
		for at := 0; ; at += 1 {
			if at > 10_000 {testing.fail_now(t, "the configuration read does not end")}
			refusal := Fail_At{backing = context.temp_allocator, at = at}
			faults := Faults{refuse_fetch = true, config_memory = {fail_at_proc, &refusal}}
			result := run_plugin({"exec", row.command}, fixture_env(w, &faults), context.temp_allocator)
			said := strings.contains(result.diagnostic, row.says)
			testing.expect(t, result.code != EXIT_OK && faults.launches == 0, result.diagnostic)
			if refusal.hits == 0 {
				testing.expectf(t, said && faults.fetches == row.fetches, "%s", result.diagnostic)
				testing.expect(t, at > 8)
				break
			}
			testing.expectf(t, result.code == EXIT_FAILURE && !said && faults.fetches == 0, "%s, allocation %d: %s", row.command, at, result.diagnostic)
		}
	}

	if !layer(t, path, "[plugin.exec]\nauto_install = false\n") {return}
	off := Faults{refuse_fetch = true}
	result := run_plugin({"exec", "absent"}, fixture_env(w, &off), context.temp_allocator)
	testing.expectf(t, result.code == EXIT_USAGE && off.fetches == 0, "%s", result.diagnostic)
}

@(private = "file")
installed_again :: proc(t: ^testing.T, w: World, directory, id, scope: string) -> bool {
	source, placed := within(w.root, directory)
	if !testing.expect(t, placed && private_dir(source)) {return false}
	named := strings.concatenate({`id = "`, id, `"`}, context.temp_allocator)
	manifest, _ := strings.replace(MANIFEST, `id = "demo"`, named, 1, context.temp_allocator)
	description, described := within(source, "noko-plugin.toml")
	program, programmed := within(source, "run.sh")
	if !testing.expect(t, described && programmed && strings.contains(manifest, named)) {return false}
	if !testing.expect(t, create_file(description, transmute([]u8)manifest, 0o600)) {return false}
	if !testing.expect(t, create_file(program, transmute([]u8)string("#!/bin/sh\nexit 7\n"), 0o700)) {return false}
	return expect(t, run_node_install({id, "--source", source, "--scope", scope}, w.env, context.temp_allocator), EXIT_OK, "")
}

@(private = "file")
Interference :: enum u8 {
	Failed_Write, // the stage cannot be written whole
	Unconfirmed_Tree, // the tree rename is not synced
	Late_Destination, // another writer takes the destination before the rename
	Late_Tree, // the installed tree is replaced before the index
	Late_Sidecar, // the sidecar is replaced before the index
}

// Another writer at one point of an install. The originals are kept under other
// names, so that a replacement cannot reuse their inodes.
@(private = "file")
Rival :: struct {
	what:      Interference,
	home_root: string,
	hits:      int,
	planted:   Object_Id,
	path:      string, // the planted file whose bytes must survive
}

@(private = "file")
SENTINEL :: "another writer's bytes"

@(private = "file")
rival_at :: proc(data: rawptr, point: Install_Point) {
	r := (^Rival)(data)
	due: Install_Point = .Staged if r.what == .Late_Destination else .Before_Index
	if point != due {return}
	tree := join(r.home_root, "installed/demo")
	sidecar := join(r.home_root, "verified-releases/demo.json")
	switch r.what {
	case .Failed_Write, .Unconfirmed_Tree:
		return
	case .Late_Tree:
		if posix.rename(cstr(tree), cstr(join(r.home_root, "installed/saved"))) != 0 {return}
	case .Late_Sidecar:
		if posix.rename(cstr(sidecar), cstr(join(r.home_root, "saved.json"))) != 0 {return}
	case .Late_Destination:
	}
	object := tree
	if r.what == .Late_Sidecar {
		r.path = sidecar
		object = sidecar
	} else {
		if !private_dir(tree) {return}
		r.path = join(tree, "sentinel")
	}
	if !create_file(r.path, transmute([]u8)string(SENTINEL), 0o600) {return}
	r.planted, _ = identity_of(object)
	r.hits += 1
}

// One failed or contested release install. Only what the install itself made may
// be removed.
@(private = "file")
contested_publication :: proc(t: ^testing.T, what: Interference) {
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !installed_again(t, w, "peer", "other", "user") {return}
	home_root, rooted := store_root(w.env.home)
	source, placed := within(w.root, "source")
	if !testing.expect(t, rooted && placed) {return}
	index := join(home_root, INDEX_NAME)
	before, _, indexed := read_file(index, 1 << 20)
	files, readable := read_tree(source)
	manifest, valid := px.parse_manifest(MANIFEST)
	defer px.destroy_manifest(&manifest)
	if !testing.expect(t, indexed == .Ok && readable && valid) {return}
	release := px.Release {
		registry_id    = "local",
		plugin_id      = "demo",
		version        = "1.0.0",
		target         = "aarch64-apple-darwin",
		archive_sha256 = strings.repeat("a", 64),
		catalog_serial = 3,
	}
	for &c in release.signature_sha256 {c = 'b'}
	rival := Rival{what = what, home_root = home_root}
	faults := Faults {
		stage_write  = what == .Failed_Write,
		tree_sync    = what == .Unconfirmed_Tree,
		index_rename = what == .Late_Tree || what == .Late_Sidecar,
		at           = rival_at,
		data         = &rival,
	}
	session := Session{env = fixture_env(w, &faults)}
	session.out = strings.builder_make()
	session.diag = strings.builder_make()
	code := install(&session, home_root, home_root, home_root, files, &manifest, "https://catalog.example.test/demo.zip", &release)
	testing.expect_value(t, code, EXIT_FAILURE)
	diagnostic := strings.to_string(session.diag)

	after, _, _ := read_file(index, 1 << 20)
	testing.expect_value(t, string(after), string(before))
	serials, known := read_serials(home_root)
	testing.expect(t, known)
	testing.expect_value(t, serials["local"], u64(0))
	tree := join(home_root, "installed/demo")
	sidecar := join(home_root, "verified-releases/demo.json")
	testing.expect(t, !exists(join(home_root, "installed/.stage.demo")))

	contested := what == .Late_Destination || what == .Late_Tree || what == .Late_Sidecar
	testing.expect_value(t, rival.hits, 1 if contested else 0)
	if contested {
		object := sidecar if what == .Late_Sidecar else tree
		now, found := identity_of(object)
		testing.expect(t, found && now == rival.planted, diagnostic)
		bytes, _, status := read_file(rival.path, 1 << 20)
		testing.expect(t, status == .Ok && string(bytes) == SENTINEL, diagnostic)
	}
	switch what {
	case .Failed_Write:
		testing.expect(t, strings.contains(diagnostic, "writing the plugin failed"), diagnostic)
		testing.expect(t, !exists(tree) && !exists(sidecar))
	case .Unconfirmed_Tree:
		testing.expect(t, strings.contains(diagnostic, "not confirmed durable"), diagnostic)
		testing.expect(t, exists(join(tree, "run.sh")) && !exists(sidecar))
	case .Late_Destination:
		testing.expect(t, strings.contains(diagnostic, "writing the plugin failed"), diagnostic)
		testing.expect(t, !exists(sidecar))
	case .Late_Tree:
		// The sidecar is still this install's and goes.
		testing.expect(t, strings.contains(diagnostic, "recovery required"), diagnostic)
		testing.expect(t, !exists(sidecar))
	case .Late_Sidecar:
		testing.expect(t, strings.contains(diagnostic, "recovery required"), diagnostic)
		testing.expect(t, !exists(tree))
	}
}

// What goes wrong while an install takes back its own sidecar and tree, in that
// order, after the index rename was refused.
@(private = "file")
Capture_Case :: enum u8 {
	Swapped_Tree, // replaced between the lookup and the capture
	Swapped_Sidecar,
	Disposal_Fails, // both objects are captured and cannot be removed
	Holder_Not_Empty, // the object goes, its holder cannot
	Object_Lost, // the captured object is moved away again
}

@(private = "file")
LATER :: "a later occupant"

@(private = "file")
Capture_Rival :: struct {
	what:      Capture_Case,
	home_root: string,
	failed:    bool, // an interference could not be prepared or made
	before:    int,
	after:     int,
	owned:     [2]Object_Id, // the install's sidecar and tree as they were captured
	planted:   Object_Id, // what replaced one of them
	later:     Object_Id, // what took the public name after the capture
}

// The one private folder a cleanup made directly below home_root. A missing,
// second, shared or unlisted holder is no holder.
@(private = "file")
holder_of :: proc(home_root: string, allocator := context.temp_allocator) -> (string, bool) {
	names, listed := entry_names(home_root)
	if !listed {return "", false}
	found := ""
	for name in names {
		if !strings.has_prefix(name, ".discard.") {continue}
		if found != "" {return "", false}
		found = name
	}
	path, placed := within(home_root, found, allocator)
	if !placed {return "", false}
	spelled, error := strings.clone_to_cstring(path, allocator)
	if error != nil || spelled == nil {return "", false}
	s: posix.stat_t
	if posix.lstat(spelled, &s) != .OK {return "", false}
	mode := mode_of(s)
	if mode & TYPE_MASK != TYPE_DIR || mode & 0o777 != 0o700 || u32(s.st_uid) != u32(posix.geteuid()) {return "", false}
	return path, true
}

// The two operations an interference performs on a holder.
@(private = "file")
Holder_Effects :: struct {
	data:   rawptr, // lifetime: owned by the test frame that calls disturb_holder
	create: proc(data: rawptr, name: cstring) -> bool, // name is borrowed for the call
	move:   proc(data: rawptr, from, to: cstring) -> bool,
}

@(private = "file")
create_sentinel :: proc(_: rawptr, name: cstring) -> bool {
	return create_named(name, transmute([]u8)string(SENTINEL), 0o600)
}

@(private = "file")
move_object :: proc(_: rawptr, from, to: cstring) -> bool {
	return posix.rename(from, to) == 0
}

// Neither operation is attempted unless every path below the verified holder was
// prepared whole.
@(private = "file")
disturb_holder :: proc(what: Capture_Case, home_root: string, effects: Holder_Effects, allocator := context.temp_allocator) -> bool {
	holder := holder_of(home_root, allocator) or_return
	#partial switch what {
	case .Holder_Not_Empty:
		kept := within(holder, "kept", allocator) or_return
		name, error := strings.clone_to_cstring(kept, allocator)
		if error != nil || name == nil {return false}
		return effects.create(effects.data, name)
	case .Object_Lost:
		object := within(holder, "object", allocator) or_return
		moved := within(home_root, "moved-away", allocator) or_return
		from, from_error := strings.clone_to_cstring(object, allocator)
		to, to_error := strings.clone_to_cstring(moved, allocator)
		if from_error != nil || to_error != nil || from == nil || to == nil {return false}
		return effects.move(effects.data, from, to)
	}
	return false
}

// Put a fresh object holding text at path: a folder for the tree, else a file.
@(private = "file")
plant :: proc(path, text: string, folder: bool) -> (Object_Id, bool) {
	file := path
	if folder {
		if !private_dir(path) {return {}, false}
		file = join(path, "sentinel")
	}
	if !create_file(file, transmute([]u8)text, 0o600) {return {}, false}
	return identity_of(path)
}

@(private = "file")
capture_at :: proc(data: rawptr, point: Install_Point) {
	r := (^Capture_Rival)(data)
	paths := [2]string{join(r.home_root, "verified-releases/demo.json"), join(r.home_root, "installed/demo")}
	#partial switch point {
	case .Before_Capture:
		at := r.before
		r.before += 1
		if at > 1 {return}
		r.owned[at], _ = identity_of(paths[at])
		swapped := r.what == .Swapped_Sidecar && at == 0 || r.what == .Swapped_Tree && at == 1
		if !swapped {return}
		if posix.rename(cstr(paths[at]), cstr(join(r.home_root, "saved"))) != 0 {return}
		r.planted, _ = plant(paths[at], SENTINEL, at == 1)
	case .After_Capture:
		at := r.after
		r.after += 1
		switch r.what {
		case .Swapped_Sidecar:
			if at == 0 {r.later, _ = plant(paths[0], LATER, false)}
		case .Swapped_Tree:
			if at == 1 {r.later, _ = plant(paths[1], LATER, true)}
		case .Holder_Not_Empty, .Object_Lost:
			if at == 0 && !disturb_holder(r.what, r.home_root, {create = create_sentinel, move = move_object}) {r.failed = true}
		case .Disposal_Fails:
		}
	}
}

// The paths that the diagnostic lines starting with prefix name, in order.
@(private = "file")
reported :: proc(diagnostic, prefix: string) -> []string {
	found := make([dynamic]string)
	rest := diagnostic
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, prefix) {append(&found, line[len(prefix):])}
	}
	return found[:]
}

@(private = "file")
holds :: proc(path, text: string) -> bool {
	data, _, status := read_file(path, 1 << 20)
	return status == .Ok && string(data) == text
}

@(private = "file")
captured_cleanup :: proc(t: ^testing.T, what: Capture_Case) {
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !installed_again(t, w, "peer", "other", "user") {return}
	home_root, rooted := store_root(w.env.home)
	source, placed := within(w.root, "source")
	if !testing.expect(t, rooted && placed) {return}
	files, readable := read_tree(source)
	manifest, valid := px.parse_manifest(MANIFEST)
	defer px.destroy_manifest(&manifest)
	if !testing.expect(t, readable && valid) {return}
	release := px.Release {
		registry_id    = "local",
		plugin_id      = "demo",
		version        = "1.0.0",
		target         = "aarch64-apple-darwin",
		archive_sha256 = strings.repeat("a", 64),
		catalog_serial = 3,
	}
	for &c in release.signature_sha256 {c = 'b'}
	rival := Capture_Rival{what = what, home_root = home_root}
	faults := Faults {
		index_rename = true,
		disposal     = what == .Disposal_Fails,
		at           = capture_at,
		data         = &rival,
	}
	session := Session{env = fixture_env(w, &faults)}
	session.out = strings.builder_make()
	session.diag = strings.builder_make()
	code := install(&session, home_root, home_root, home_root, files, &manifest, "https://catalog.example.test/demo.zip", &release)
	testing.expect_value(t, code, EXIT_FAILURE)
	diagnostic := strings.to_string(session.diag)
	testing.expect_value(t, rival.before, 2)
	testing.expect_value(t, rival.after, 2)
	testing.expect(t, !rival.failed, diagnostic)

	tree := join(home_root, "installed/demo")
	sidecar := join(home_root, "verified-releases/demo.json")
	retained := reported(diagnostic, "plugin store recovery required; retained at: ")
	switch what {
	case .Swapped_Tree, .Swapped_Sidecar:
		folder := what == .Swapped_Tree
		public := tree if folder else sidecar
		testing.expect_value(t, len(retained), 1)
		if len(retained) != 1 {return}
		held, found := identity_of(retained[0])
		testing.expect(t, found && held == rival.planted, diagnostic)
		testing.expect(t, holds(join(retained[0], "sentinel") if folder else retained[0], SENTINEL), diagnostic)
		// The later occupant of the public name is left alone.
		now, present := identity_of(public)
		testing.expect(t, present && now == rival.later, diagnostic)
		testing.expect(t, holds(join(public, "sentinel") if folder else public, LATER))
		// The object that was swapped away and the other object of the install.
		saved, kept := identity_of(join(home_root, "saved"))
		testing.expect(t, kept && saved == rival.owned[1 if folder else 0])
		testing.expect(t, !exists(sidecar if folder else tree))
	case .Disposal_Fails:
		testing.expect_value(t, len(retained), 2)
		if len(retained) != 2 {return}
		for path, i in retained {
			held, found := identity_of(path)
			testing.expect(t, found && held == rival.owned[i], diagnostic)
		}
		testing.expect(t, holds(join(retained[1], "run.sh"), "#!/bin/sh\nexit 7\n"))
		testing.expect(t, !exists(tree) && !exists(sidecar))
	case .Holder_Not_Empty:
		left := reported(diagnostic, "plugin store recovery required; object removed, its holder remains at: ")
		testing.expect(t, len(retained) == 0 && len(left) == 1, diagnostic)
		testing.expect(t, !strings.contains(diagnostic, "empty"), diagnostic)
		if len(left) != 1 {return}
		holder, held_once := holder_of(home_root)
		testing.expect(t, held_once)
		testing.expect_value(t, left[0], holder)
		testing.expect(t, holds(join(left[0], "kept"), SENTINEL) && !exists(join(left[0], "object")))
		testing.expect(t, !exists(tree) && !exists(sidecar))
	case .Object_Lost:
		unknown := reported(diagnostic, "plugin store recovery required; location unconfirmed, check: ")
		testing.expect(t, len(retained) == 0 && len(unknown) == 1, diagnostic)
		if len(unknown) != 1 {return}
		testing.expect(t, is_directory(unknown[0]) && !exists(join(unknown[0], "object")))
		moved, kept := identity_of(join(home_root, "moved-away"))
		testing.expect(t, kept && moved == rival.owned[0])
		testing.expect(t, !strings.contains(diagnostic, sidecar), diagnostic)
	}
}

// One verified release install through the publication step, with the index
// rename or only its directory sync failing.
@(test)
publication_faults_keep_what_the_index_names :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for what in Interference {
		contested_publication(t, what)
	}
	for what in Capture_Case {
		captured_cleanup(t, what)
	}
	for visible in ([]bool{true, false}) {
		w, made := make_world(t)
		if !made {return}
		defer remove_world(w)
		if !installed_again(t, w, "peer", "other", "user") {return}
		home_root, rooted := store_root(w.env.home)
		source, placed := within(w.root, "source")
		if !testing.expect(t, rooted && placed) {return}
		index := join(home_root, INDEX_NAME)
		before, _, indexed := read_file(index, 1 << 20)
		files, readable := read_tree(source)
		manifest, valid := px.parse_manifest(MANIFEST)
		defer px.destroy_manifest(&manifest)
		if !testing.expect(t, indexed == .Ok && readable && valid) {return}
		release := px.Release {
			registry_id    = "local",
			plugin_id      = "demo",
			version        = "1.0.0",
			target         = "aarch64-apple-darwin",
			archive_sha256 = strings.repeat("a", 64),
			catalog_serial = 3,
		}
		for &c in release.signature_sha256 {c = 'b'}
		faults := Faults{index_sync = visible, index_rename = !visible}
		session := Session{env = fixture_env(w, &faults)}
		session.out = strings.builder_make()
		session.diag = strings.builder_make()
		code := install(&session, home_root, home_root, home_root, files, &manifest, "https://catalog.example.test/demo.zip", &release)
		testing.expect_value(t, code, EXIT_FAILURE)

		store, loaded := load_store(home_root)
		testing.expect(t, loaded)
		_, recorded := find_record(&store, "demo")
		_, peer := find_record(&store, "other")
		testing.expect(t, peer)
		tree := join(home_root, "installed/demo")
		sidecar := join(home_root, "verified-releases/demo.json")
		serials, known := read_serials(home_root)
		testing.expect(t, known)
		if visible {
			testing.expect(t, strings.contains(strings.to_string(session.diag), "not confirmed durable"), strings.to_string(session.diag))
			testing.expect(t, recorded)
			program, _, status := read_file(join(tree, "run.sh"), 1 << 20)
			testing.expect(t, status == .Ok && string(program) == "#!/bin/sh\nexit 7\n")
			text, _, read := read_file(sidecar, 1 << 20)
			testing.expect_value(t, read, Read_Status.Ok)
			verified, decoded := reg.decode_verified(string(text), home_root, context.allocator)
			testing.expect_value(t, decoded, reg.Status.Ok)
			testing.expect(t, verified.identity.plugin == "demo" && verified.identity.version == "1.0.0")
			tree_sum, summed := tree_digest(files)
			testing.expect(t, summed)
			testing.expect_value(t, verified.tree_digest, string(tree_sum[:]))
			testing.expect_value(t, serials["local"], u64(3))
		} else {
			testing.expect(t, strings.contains(strings.to_string(session.diag), "publishing the plugin record failed"))
			after, _, _ := read_file(index, 1 << 20)
			testing.expect_value(t, string(after), string(before))
			testing.expect(t, !recorded && !exists(tree) && !exists(sidecar))
			testing.expect_value(t, serials["local"], u64(0))
		}
	}
}

// A collection that is lost is neither an absence nor a single match.
@(test)
incomplete_lookup_neither_fetches_nor_launches :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	// A catalog is configured, so an absent command would be fetched.
	publisher: Publisher
	if !publisher_make(t, &publisher) || !write_config(t, w, &publisher) {return}
	run :: proc(w: World, argv: []string, collect_at: int) -> (Result, Faults) {
		faults := Faults{collect_at = collect_at, refuse_fetch = true}
		result := run_plugin(argv, fixture_env(w, &faults), context.temp_allocator)
		return result, faults
	}
	absent, seen := run(w, {"exec", "hello"}, 0)
	testing.expect(t, absent.code != EXIT_OK && seen.fetches == 1 && seen.launches == 0, absent.diagnostic)
	_, lost := run(w, {"exec", "hello"}, 1)
	testing.expect(t, lost.fetches == 0 && lost.launches == 0)

	if !installed(t, w) {return}
	one, single := run(w, {"exec", "hello"}, 0)
	testing.expect(t, one.code == 7 && single.fetches == 0 && single.launches == 1, one.diagnostic)

	if !installed_again(t, w, "project-source", "demo", "project") {return}
	two, ambiguous := run(w, {"exec", "hello"}, 0)
	testing.expect(t, two.code == EXIT_FAILURE && ambiguous.fetches == 0 && ambiguous.launches == 0)
	testing.expect(t, strings.contains(two.diagnostic, px.launch_refusal_text(.Ambiguous)), two.diagnostic)
	// The path, the C name and the bytes of either installed manifest. A match
	// that was not read must not leave the other one as the only declaration.
	for admission in 1 ..= 2 {
		for site in 0 ..< 3 {
			refusal := Fail_At{backing = context.temp_allocator, at = site}
			faults := Faults{refuse_fetch = true, lost_admission = admission, lost_read = {fail_at_proc, &refusal}}
			result := run_plugin({"exec", "hello"}, fixture_env(w, &faults), context.temp_allocator)
			testing.expect_value(t, refusal.hits, 1)
			testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, LOOKUP_FAILED), "match %d, site %d: %s", admission, site, result.diagnostic)
			testing.expect(t, faults.fetches == 0 && faults.launches == 0)
			testing.expect_value(t, faults.acquired, admission - 1)
			testing.expect_value(t, faults.released, faults.acquired)
		}
	}
	unlisted := Fail_At{backing = context.temp_allocator, at = 2}
	listing := Faults{lost_admission = 1, lost_read = {fail_at_proc, &unlisted}}
	list := run_plugin({"exec", "--list"}, fixture_env(w, &listing), context.temp_allocator)
	testing.expect_value(t, unlisted.hits, 1)
	testing.expectf(t, list.code == EXIT_FAILURE && list.out == "" && strings.contains(list.diagnostic, LOOKUP_FAILED), "%s", list.diagnostic)
	// Two stores, then two matches: each collection fails in turn.
	for at in 1 ..= 4 {
		result, faults := run(w, {"exec", "hello"}, at)
		testing.expect_value(t, faults.collected, at)
		testing.expect(t, result.code == EXIT_FAILURE && faults.fetches == 0 && faults.launches == 0)
		testing.expectf(t, strings.contains(result.diagnostic, "plugin lookup is incomplete"), "%d: %s", at, result.diagnostic)
	}
}

// Adds up what one digest asks for.
@(private = "file")
Counted :: struct {
	backing:   mem.Allocator,
	requested: int,
}

@(private = "file")
counted_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Counted)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		c.requested += size
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The expected sum was computed outside Odin from the frame: files in byte order
// of their paths, each with big endian lengths, 0o700 or 0o600, 'f' and bytes.
@(test)
tree_digest_matches_a_fixed_vector_without_copying_contents :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	binary := []u8{0, 255, 0, 10}
	a := Tree_File{"run.sh", true, transmute([]u8)string("#!/bin/sh\n")}
	b := Tree_File{"a/empty", false, nil}
	c := Tree_File{"z.bin", false, binary}
	d := Tree_File{"a.txt", false, transmute([]u8)string("hi")}
	for order in ([3][4]Tree_File{{a, b, c, d}, {d, c, b, a}, {c, a, d, b}}) {
		files := order
		sum, ok := tree_digest(files[:])
		testing.expect(t, ok)
		testing.expect_value(t, string(sum[:]), "474d95d3f499789491941e45e9d6af3afb1090c466dd6de3d9c07eebbda8d7a1")
	}
	one := [1]Tree_File{a}
	sum, ok := tree_digest(one[:])
	single := reg.single_file_tree_digest(a.path, 0o700, a.data)
	testing.expect(t, ok)
	testing.expect_value(t, string(sum[:]), string(single[:]))

	// The scratch is one reference per file, whatever the files hold.
	payload := make([]u8, MAX_TREE_BYTES - 16)
	for data in ([2][]u8{nil, payload}) {
		files := [2]Tree_File{{"one", false, data}, {"two", false, nil}}
		counter := Counted{backing = context.temp_allocator}
		_, summed := tree_digest(files[:], {counted_proc, &counter})
		testing.expect(t, summed)
		testing.expect_value(t, counter.requested, 2 * size_of(^Tree_File))
	}
}

// Refuses allocation number `at`, or the first of `size` bytes, and grants the
// others.
@(private)
Fail_At :: struct {
	backing:        mem.Allocator,
	at, size:       int,
	seen, hits:     int,
	later:          int, // allocations asked for after the refusal
	trace:          ^Setup_Trace,
	frontier:       int,
}

@(private)
fail_at_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail_At)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.hits > 0 {f.later += 1}
		f.seen += 1
		refused := f.seen - 1 == f.at
		if f.size > 0 {refused = f.hits == 0 && size == f.size}
		if refused {
			f.hits += 1
			if f.trace != nil {f.frontier = f.trace.count}
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
RECORDED :: `{"local":2,"other-reg":9}`

// A store with one peer and a recorded watermark, ready for a release install.
@(private = "file")
Release_World :: struct {
	world:     World,
	home_root: string,
	files:     []Tree_File,
	index:     string,
}

@(private = "file")
release_world :: proc(t: ^testing.T) -> (out: Release_World, ready: bool) {
	out.world = make_world(t) or_return
	installed_again(t, out.world, "peer", "other", "user") or_return
	rooted, readable: bool
	out.home_root, rooted = store_root(out.world.env.home)
	source, placed := within(out.world.root, "source")
	if !testing.expect(t, rooted && placed) {return}
	out.files, readable = read_tree(source)
	serials, named := within(out.home_root, SERIALS_NAME)
	if !testing.expect(t, readable && named) {return}
	if !testing.expect(t, create_file(serials, transmute([]u8)string(RECORDED), 0o600)) {return}
	before, _, status := read_file(join(out.home_root, INDEX_NAME), 1 << 20)
	out.index = string(before)
	return out, testing.expect_value(t, status, Read_Status.Ok)
}

// Installs release "demo" with serial 3 and returns the diagnostic.
@(private = "file")
install_release :: proc(t: ^testing.T, w: Release_World, faults: ^Faults, project := "") -> (code: int, diagnostic: string) {
	manifest, valid := px.parse_manifest(MANIFEST)
	defer px.destroy_manifest(&manifest)
	// -1 is no exit code, so a failed setup satisfies no expectation.
	if !testing.expect(t, valid) {return -1, ""}
	release := px.Release {
		registry_id    = "local",
		plugin_id      = "demo",
		version        = "1.0.0",
		target         = "aarch64-apple-darwin",
		archive_sha256 = strings.repeat("a", 64),
		catalog_serial = 3,
	}
	for &c in release.signature_sha256 {c = 'b'}
	session := Session{env = fixture_env(w.world, faults)}
	session.out = strings.builder_make()
	session.diag = strings.builder_make()
	target := project == "" ? w.home_root : project
	code = install(&session, target, w.home_root, target, w.files, &manifest, "https://catalog.example.test/demo.zip", &release)
	return code, strings.to_string(session.diag)
}

@(private = "file")
serial_file :: proc(t: ^testing.T, w: Release_World, loc := #caller_location) -> string {
	data, mode, status := read_file(join(w.home_root, SERIALS_NAME), 1 << 20)
	testing.expect_value(t, status, Read_Status.Ok, loc = loc)
	testing.expect_value(t, mode & 0o777, u32(0o600), loc = loc)
	return string(data)
}

@(test)
an_install_that_cannot_prepare_changes_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, ready := release_world(t)
	defer remove_world(w.world)
	if !ready {return}
	tree := join(w.home_root, "installed/demo")
	sidecar := join(w.home_root, "verified-releases/demo.json")
	faulted := 0
	for at := 0; ; at += 1 {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
		defer virtual.arena_destroy(&arena)
		fail := Fail_At{backing = virtual.arena_allocator(&arena), at = at}
		faults := Faults{scratch = {fail_at_proc, &fail}}
		code, diagnostic := install_release(t, w, &faults)
		if fail.hits == 0 {
			testing.expect_value(t, code, EXIT_OK)
			break
		}
		faulted += 1
		testing.expectf(t, code == EXIT_FAILURE, "allocation %d was lost and the install went on: %s", at, diagnostic)
		testing.expect(t, !exists(tree) && !exists(sidecar) && !exists(join(w.home_root, "installed/.stage.demo")))
		after, _, _ := read_file(join(w.home_root, INDEX_NAME), 1 << 20)
		testing.expect_value(t, string(after), w.index)
		testing.expect_value(t, serial_file(t, w), RECORDED)
		no_serial_stage(t, w.home_root)
		if code != EXIT_FAILURE {return}
	}
	// Digests, sorted references, the recorded serials and the new text.
	testing.expect(t, faulted >= 4, "the preparation was hardly faulted")
	testing.expect(t, exists(tree) && exists(sidecar))
	no_serial_stage(t, w.home_root)
	testing.expect_value(t, serial_file(t, w), `{"local":3,"other-reg":9}`)
}

@(test)
a_serial_that_is_not_recorded_is_named_after_the_publication :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Row :: struct {
		rename, sync:    bool,
		recorded, says: string,
	}
	for row in ([2]Row {
		{true, false, RECORDED, "recording the catalog serial failed; the plugin is kept"},
		{false, true, `{"local":3,"other-reg":9}`, "written but not confirmed durable"},
	}) {
		w, ready := release_world(t)
		defer remove_world(w.world)
		if !ready {return}
		faults := Faults{serial_rename = row.rename, serial_sync = row.sync}
		code, diagnostic := install_release(t, w, &faults)
		testing.expect_value(t, code, EXIT_FAILURE)
		testing.expect(t, strings.contains(diagnostic, row.says), diagnostic)
		testing.expect_value(t, serial_file(t, w), row.recorded)
		no_serial_stage(t, w.home_root)
		// The index names the plugin and its tree and sidecar stay.
		store, loaded := load_store(w.home_root)
		testing.expect(t, loaded)
		_, named := find_record(&store, "demo")
		testing.expect(t, named)
		testing.expect(t, exists(join(w.home_root, "installed/demo/run.sh")))
		testing.expect(t, exists(join(w.home_root, "verified-releases/demo.json")))
	}
}

@(test)
the_watermark_keeps_every_registry_and_never_falls :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	render :: proc(t: ^testing.T, recorded: Serials, id: string, serial: u64, expected: string, loc := #caller_location) {
		text, ok := render_serials(recorded, id, serial, context.temp_allocator)
		testing.expect(t, ok, loc = loc)
		testing.expect_value(t, string(text), expected, loc = loc)
	}
	render(t, nil, "local", 3, `{"local":3}`)
	recorded := make(Serials)
	recorded["zeta"] = 1
	recorded["local"] = 5
	recorded["a\""] = 18446744073709551615
	render(t, recorded, "local", 3, `{"a\"":18446744073709551615,"local":5,"zeta":1}`)
	render(t, recorded, "local", 8, `{"a\"":18446744073709551615,"local":8,"zeta":1}`)
	render(t, recorded, "mid", 2, `{"a\"":18446744073709551615,"local":5,"mid":2,"zeta":1}`)
	testing.expect_value(t, len(recorded), 3)
	// A text that could not be read back is not written.
	text, ok := render_serials(nil, strings.repeat("k", MAX_SERIALS_BYTES), 1, context.temp_allocator)
	testing.expect(t, !ok && text == nil)
}

// A publisher with a fixed synthetic key.
@(private)
Publisher :: struct {
	private: ed25519.Private_Key,
	public:  [32]u8,
}

@(private)
hex_text :: proc(bytes: []u8) -> string {
	b := strings.builder_make()
	for v in bytes {fmt.sbprintf(&b, "%02x", v)}
	return strings.to_string(b)
}

@(private)
publisher_make :: proc(t: ^testing.T, p: ^Publisher) -> bool {
	seed: [32]u8
	for &b, i in seed {b = u8(i + 1)}
	if !testing.expect(t, ed25519.private_key_set_bytes(&p.private, seed[:])) {return false}
	public: ed25519.Public_Key
	ed25519.public_key_set_priv(&public, &p.private)
	ed25519.public_key_bytes(&public, p.public[:])
	return true
}

@(private = "file")
Archive_Write :: proc(out: ^[dynamic]u8, block: []u8, data: rawptr) -> (int, mem.Allocator_Error)

@(private = "file")
archive_append :: proc(out: ^[dynamic]u8, block: []u8, _: rawptr) -> (int, mem.Allocator_Error) {
	return append(out, ..block)
}

@(private = "file")
archive_write :: proc(out: ^[dynamic]u8, block: []u8, write: Archive_Write, data: rawptr) -> bool {
	count, err := write(out, block, data)
	return err == nil && count == len(block)
}

@(private = "file")
archive_octal :: proc(digits: []u8, value: u64) -> bool {
	left := value
	for i := len(digits) - 1; i >= 0; i -= 1 {
		digits[i] = '0' + u8(left & 7)
		left >>= 3
	}
	return left == 0
}

@(private = "file")
archive_member :: proc(out: ^[dynamic]u8, name, mode, content: string, write: Archive_Write, data: rawptr) -> bool {
	head, zeros: [512]u8
	copy(head[0:100], name)
	copy(head[100:108], mode)
	if !archive_octal(head[124:135], u64(len(content))) {return false}
	for i in 148 ..< 156 {head[i] = ' '}
	head[156] = '0'
	copy(head[257:], "ustar")
	sum: u64
	for c in head {sum += u64(c)}
	if !archive_octal(head[148:154], sum) {return false}
	head[154] = 0
	padding := (512 - len(content) % 512) % 512
	return archive_write(out, head[:], write, data) &&
		archive_write(out, transmute([]u8)content, write, data) &&
		(padding == 0 || archive_write(out, zeros[:padding], write, data))
}

// The caller owns the entire array on success.
@(private = "file")
build_release_archive :: proc(manifest, script: string, allocator: mem.Allocator, write: Archive_Write = archive_append, data: rawptr = nil) -> ([dynamic]u8, bool) {
	// Leave room for two headers, two padded tails and the trailer.
	if len(manifest) > max(int) - 3072 || len(script) > max(int) - 3072 - len(manifest) {return nil, false}
	out := make([dynamic]u8, allocator)
	complete := false
	defer if !complete {delete(out)}
	trailer: [1024]u8
	if !archive_member(&out, "noko-plugin.toml", "0000600", manifest, write, data) ||
	   !archive_member(&out, "run.sh", "0000700", script, write, data) ||
	   !archive_write(&out, trailer[:], write, data) {return nil, false}
	complete = true
	return out, true
}

@(private = "file")
ARCHIVE_SCRIPT :: "#!/bin/sh\nexit 7\n"

// Required fixture. The view borrows the temporary arena until it resets.
@(private)
release_archive :: proc(manifest: string, script := ARCHIVE_SCRIPT) -> []u8 {
	out, ok := build_release_archive(manifest, script, context.temp_allocator)
	if !ok {panic("could not build release archive fixture")}
	return out[:]
}

@(private = "file")
Archive_Write_Fault :: struct {
	at, calls: int,
	short: bool,
}

@(private = "file")
archive_refuse_write :: proc(out: ^[dynamic]u8, block: []u8, data: rawptr) -> (int, mem.Allocator_Error) {
	fault := (^Archive_Write_Fault)(data)
	fault.calls += 1
	if fault.calls == fault.at {
		if fault.short {return archive_append(out, block[:len(block) - 1], nil)}
		return 0, .Out_Of_Memory
	}
	return archive_append(out, block, nil)
}

@(private = "file")
release_archive_controls :: proc(t: ^testing.T) {
	allocator := context.allocator
	contents: [513]u8
	for &b in contents {b = 'x'}
	for manifest in ([5]string{"abc", string(contents[:511]), string(contents[:512]), string(contents[:513]), ""}) {
		counter := Fail_At{backing = allocator, at = -1}
		a := mem.Allocator{fail_at_proc, &counter}
		out, ok := build_release_archive(manifest, ARCHIVE_SCRIPT, a)
		defer delete(out)
		if !testing.expect(t, ok) {return}
		end := 512 + len(manifest)
		next := (end + 511) / 512 * 512
		if !testing.expect_value(t, len(out), next + 2048) {return}
		testing.expect_value(t, string(out[512:end]), manifest)
		testing.expect_value(t, string(out[next + 512:next + 512 + len(ARCHIVE_SCRIPT)]), ARCHIVE_SCRIPT)
		for padding in ([3][]u8{out[end:next], out[next + 512 + len(ARCHIVE_SCRIPT):next + 1024], out[len(out)-1024:]}) {
			for b in padding {
				if !testing.expect_value(t, b, u8(0)) {return}
			}
		}
		if manifest == "abc" {
			testing.expect_value(t, len(out), 3072)
			digest: [64]u8
			testing.expect_value(t, reg.digest_hex(out[:], &digest), "f27b6aadf505334f023c4bbb5493d8e00ef8e0ebeee0d102e49e9894b17f3d08")
		}
		for at in 0 ..< counter.seen {
			fault := Fail_At{backing = allocator, at = at}
			partial, built := build_release_archive(manifest, ARCHIVE_SCRIPT, {fail_at_proc, &fault})
			defer delete(partial)
			if !testing.expect(t, !built && partial == nil && fault.hits == 1 && fault.later == 0) {return}
		}
	}

	// One-byte capacity admits a partial write on growth refusal. Zero capacity admits none.
	for spare in ([2]int{1, 0}) {
		fault := Fail_At{backing = allocator, at = -1}
		out, err := make([dynamic]u8, 2, 2 + spare, mem.Allocator{fail_at_proc, &fault})
		if !testing.expect(t, err == nil) {return}
		defer delete(out)
		fault.at = fault.seen
		block := [2]u8{1, 2}
		testing.expect(t, !archive_write(&out, block[:], archive_append, nil))
		testing.expect_value(t, len(out), 2 + spare)
		testing.expect(t, fault.hits == 1 && fault.later == 0)
	}

	// Both members have a nonempty padding block. Refuse each of the seven
	// writes in turn, including a short count without an allocator error.
	for short in ([2]bool{false, true}) {
		for block in 1 ..= 7 {
			fault := Archive_Write_Fault{at = block, short = short}
			partial, built := build_release_archive("abc", ARCHIVE_SCRIPT, allocator, archive_refuse_write, &fault)
			defer delete(partial)
			if !testing.expect(t, !built && partial == nil && fault.calls == block) {return}
		}
	}
}

@(private)
Package :: struct {
	id, command: string,
}

@(private)
package_manifest :: proc(p: Package) -> string {
	return strings.concatenate({"id = \"", p.id, "\"\nname = \"N\"\nversion = \"1.0.0\"\n[[commands]]\nname = \"", p.command,
		"\"\nexecutable = \"run.sh\"\nstdin = \"stream\"\n"})
}

@(private)
signed_index :: proc(p: ^Publisher, packages: []Package, origin := "http://127.0.0.1:9", serial: u64 = 1) -> []u8 {
	ids, manifests := make([]string, len(packages)), make([]string, len(packages))
	for item, i in packages {ids[i], manifests[i] = item.id, package_manifest(item)}
	return signed_manifests(p, ids, manifests, origin, serial)
}

// The index of the releases ids[i] made from manifests[i], each in an archive
// with script.
@(private)
signed_manifests :: proc(p: ^Publisher, ids, manifests: []string, origin := "http://127.0.0.1:9", serial: u64 = 1, script := "#!/bin/sh\nexit 7\n") -> []u8 {
	key_hex: [64]u8
	key_id := strings.clone(reg.digest_hex(p.public[:], &key_hex))
	b := strings.builder_make()
	strings.write_string(&b, `{"registry":{"id":"local"},"packages":[`)
	for id, i in ids {
		manifest := manifests[i]
		manifest_pin := strings.concatenate({"sha256:", hex_of(transmute([]u8)manifest)})
		archive_pin := strings.concatenate({"sha256:", hex_of(release_archive(manifest, script))})
		message := px.signing_message("local", id, "1.0.0", "any", manifest_pin, archive_pin, serial)
		signature: [64]u8
		ed25519.sign(&p.private, transmute([]u8)message, signature[:])
		if i > 0 {strings.write_byte(&b, ',')}
		fmt.sbprintf(&b, `{{"name":"%s","archiveURL":"%s/%s.tar","archiveSHA256":"%s","pluginRelease":`, id, origin, id, archive_pin)
		fmt.sbprintf(&b, `{{"registryId":"local","pluginId":"%s","version":"1.0.0","target":"any","manifestSHA256":"%s",`, id, manifest_pin)
		fmt.sbprintf(&b, `"archiveSHA256":"%s","catalogSerial":%d,"manifest":`, archive_pin, serial)
		json_string(&b, manifest)
		fmt.sbprintf(&b, `,"signatures":[{{"algorithm":"ed25519","keyId":"%s","signature":"%s"}}]}}}}`, key_id, hex_text(signature[:]))
	}
	strings.write_string(&b, "]}")
	return transmute([]u8)strings.to_string(b)
}

// The parents are private directories of this world before anything is removed.
@(private)
write_config :: proc(t: ^testing.T, w: World, p: ^Publisher, denied := "") -> bool {
	for name in ([2]string{".config", ".config/noko"}) {
		directory, placed := within(w.env.home, name)
		if !testing.expect(t, placed && private_dir(directory)) {return false}
	}
	path, named := within(w.env.home, ".config/noko/config.toml")
	if !testing.expect(t, named) {return false}
	_ = posix.unlink(cstr(path))
	rules := denied == "" ? "" : strings.concatenate({"[plugin.exec]\ndenied_commands = [\"", denied, "\"]\n"})
	config := strings.concatenate({rules, "[plugin.catalog]\nurl = \"http://127.0.0.1:9/index.json\"\nregistry_id = \"local\"\nkeys = [\"ed25519:", hex_text(p.public[:]), "\"]\n"})
	return testing.expect(t, create_file(path, transmute([]u8)config, 0o600))
}

// One operation, which must release every arena it took. False stops the test.
@(private = "file")
balanced :: proc(t: ^testing.T, w: World, argv: []string, faults: ^Faults, code: int, says: string, taken: int, loc := #caller_location) -> bool {
	result := run_plugin(argv, fixture_env(w, faults), context.temp_allocator)
	coded := testing.expectf(t, result.code == code, "code %d: %s", result.code, result.diagnostic, loc = loc)
	said := testing.expect(t, strings.contains(result.out, says) || strings.contains(result.diagnostic, says), result.diagnostic, loc = loc)
	took := testing.expect_value(t, faults.acquired, taken, loc = loc)
	gave := testing.expect_value(t, faults.released, faults.acquired, loc = loc)
	offline := testing.expect_value(t, faults.transports, 0, loc = loc)
	return coded && said && took && gave && offline
}

// What another writer is given, and whether it made its whole change.
// lifetime: owned by the test frame, which outlives the operation that calls.
@(private = "file")
Change :: struct {
	home_root: string,
	done:      bool,
}

// Another writer that changes the command after it was installed, keeping the
// record consistent with the new manifest.
@(private = "file")
change_command :: proc(data: rawptr, point: Install_Point) {
	change := (^Change)(data)
	if point != .Published {return}
	directory, placed := within(change.home_root, "installed/remote")
	path, named := within(change.home_root, "installed/remote/noko-plugin.toml")
	index_path, indexed := within(change.home_root, INDEX_NAME)
	if !placed || !named || !indexed {return}
	old, _, described := read_file(path, 1 << 20)
	index, _, listed := read_file(index_path, 1 << 20)
	if described != .Ok || listed != .Ok || strings.count(string(old), `stdin = "stream"`) != 1 {return}
	changed, _ := strings.replace(string(old), `stdin = "stream"`, `stdin = "buffered"`, 1)
	before, after := hex_of(old), hex_of(transmute([]u8)changed)
	if len(before) != DIGEST_BYTES || len(after) != DIGEST_BYTES || strings.count(string(index), before) != 1 {return}
	repinned, _ := strings.replace(string(index), before, after, 1)
	if replace_file(directory, "noko-plugin.toml", transmute([]u8)changed) != .Durable {return}
	change.done = replace_file(change.home_root, INDEX_NAME, transmute([]u8)repinned) == .Durable
}

// Every release of the catalog and every installed manifest is released. An
// offer is two arenas, an admitted manifest one.
@(test)
every_listed_and_offered_manifest_is_released :: proc(t: ^testing.T) {
	release_archive_controls(t)
	context.allocator = context.temp_allocator
	publisher: Publisher
	if !publisher_make(t, &publisher) {return}
	remote := Package{"remote", "hello"}
	extra := Package{"extra", "other"}
	twin := Package{"twin", "hello"}
	three := signed_index(&publisher, {remote, extra, twin})
	two := signed_index(&publisher, {extra, remote})
	archive := release_archive(package_manifest(remote))
	wrong := release_archive(package_manifest(extra))
	if !testing.expect(t, len(three) > 0 && len(two) > 0 && len(archive) > 0 && len(wrong) > 0) {return}

	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !write_config(t, w, &publisher) {return}
	ambiguous := Faults{catalog_index = three}
	if !balanced(t, w, {"exec", "hello"}, &ambiguous, EXIT_FAILURE, px.launch_refusal_text(.Ambiguous), 6) {return}

	if !write_config(t, w, &publisher, "hello loud") {return}
	denied := Faults{catalog_index = two}
	if !balanced(t, w, {"exec", "hello", "--", "loud"}, &denied, EXIT_FAILURE, px.launch_refusal_text(.Denied), 4) {return}
	if !write_config(t, w, &publisher) {return}

	unfetched := Faults{catalog_index = two, catalog_archive = wrong}
	if !balanced(t, w, {"exec", "hello"}, &unfetched, EXIT_FAILURE, px.release_error_text(.Archive_Mismatch), 4) {return}

	installed_now := Faults{catalog_index = two, catalog_archive = archive}
	if !balanced(t, w, {"exec", "hello"}, &installed_now, 7, "", 5) {return}
	if !testing.expect_value(t, installed_now.launches, 1) {return}

	for _ in 0 ..< 3 {
		listed: Faults
		if !balanced(t, w, {"exec", "--list"}, &listed, EXIT_OK, "hello\n", 1) {return}
	}
	if !write_config(t, w, &publisher, "hello loud") {return}
	refused: Faults
	if !balanced(t, w, {"exec", "hello", "--", "loud"}, &refused, EXIT_FAILURE, px.launch_refusal_text(.Denied), 1) {return}
	if !write_config(t, w, &publisher) {return}

	if !installed_again(t, w, "project-source", "second", "project") {return}
	both: Faults
	if !balanced(t, w, {"exec", "hello"}, &both, EXIT_FAILURE, px.launch_refusal_text(.Ambiguous), 2) {return}

	home_root, rooted := store_root(w.env.home)
	if !testing.expect(t, rooted) {return}
	program, placed := within(home_root, "installed/remote/run.sh")
	if !testing.expect(t, placed && posix.unlink(cstr(program)) == .OK) {return}
	if !testing.expect(t, create_file(program, transmute([]u8)string("#!/bin/sh\nexit 0\n"), 0o700)) {return}
	drifted: Faults
	if !balanced(t, w, {"exec", "--list"}, &drifted, EXIT_OK, "skipping plugin remote", 2) {return}
	testing.expect_value(t, drifted.launches, 0)

	// A command that changed between the install and the launch.
	other, another := make_world(t)
	if !another {return}
	defer remove_world(other)
	if !write_config(t, other, &publisher) {return}
	other_root, other_rooted := store_root(other.env.home)
	if !testing.expect(t, other_rooted) {return}
	change := Change{home_root = other_root}
	changed := Faults{catalog_index = two, catalog_archive = archive, at = change_command, data = &change}
	balanced(t, other, {"exec", "hello"}, &changed, EXIT_FAILURE, "installed command differs from signed command", 5)
	testing.expect(t, change.done)
	testing.expect_value(t, changed.launches, 0)
}

// Compare each observation to the independently specified setup sequence.
@(private = "file")
check_setup_trace :: proc(t: ^testing.T, base: string, trace: ^Setup_Trace, failed: bool, frontier: int) -> bool {
	if !testing.expect(t, !trace.invalid && !trace.open_live, "setup trace overflow or unowned descriptor") {return false}
	claimed := string(trace.claimed[:trace.claimed_len])
	prefix := fmt.tprintf("%s/pluginexec.", base)
	if !testing.expect(t, strings.has_prefix(claimed, prefix) && len(claimed) == len(prefix) + 8,
	                   "setup did not claim its own child") {return false}
	forward := trace.count
	if failed {
		if !testing.expect_value(t, trace.count, frontier + 1) {return false}
		cleanup := &trace.rows[frontier]
		if !testing.expect(t, cleanup.op == .Cleanup && cleanup.result == 0 &&
		                   string(cleanup.path[:cleanup.path_len]) == claimed, "setup cleanup target or result differs") {return false}
		forward = frontier
	}
	at := 0
	next :: proc(t: ^testing.T, trace: ^Setup_Trace, at: ^int, end: int, op: Setup_Op,
	             path := "", mode: u16 = 0, generation := 0) -> ^Setup_Row {
		if at^ >= end {return nil}
		i := at^
		at^ += 1
		row := &trace.rows[i]
		if !testing.expectf(t, row.op == op && string(row.path[:row.path_len]) == path &&
		                    row.mode == mode && row.generation == generation,
		                    "setup operation %d: expected %v %q mode %o generation %d; got %v %q mode %o generation %d",
		                    i, op, path, mode, generation, row.op, string(row.path[:row.path_len]), row.mode, row.generation) {
			return nil
		}
		return row
	}
	succeeded :: proc(t: ^testing.T, row: ^Setup_Row) -> bool {
		return row != nil && testing.expect(t, row.result == 0, "setup syscall failed")
	}
	if !succeeded(t, next(t, trace, &at, forward, .Claim, fmt.tprintf("%sXXXXXXXX", prefix))) {return false}
	if at == forward {return failed}
	if !succeeded(t, next(t, trace, &at, forward, .Canonical, claimed)) {return false}
	for name in ([?]string{"home", "work", "source"}) {
		if at == forward {return failed}
		path := fmt.tprintf("%s/%s", claimed, name)
		if !succeeded(t, next(t, trace, &at, forward, .Mkdir, path, 0o700)) {return false}
		if at == forward {return failed}
		if !succeeded(t, next(t, trace, &at, forward, .Lstat, path)) {return false}
	}
	File :: struct {path, bytes: string, mode: u16}
	files := [?]File{{"source/noko-plugin.toml", MANIFEST, 0o600}, {"source/run.sh", "#!/bin/sh\nexit 7\n", 0o700}}
	for file, i in files {
		if at == forward {return failed}
		generation := i + 1
		path := fmt.tprintf("%s/%s", claimed, file.path)
		row := next(t, trace, &at, forward, .Open, path, file.mode, generation)
		if row == nil || !testing.expect(t, row.result >= 0 && row.result == int(row.fd) &&
		                              row.flags == {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, "setup open flags or descriptor differ") {return false}
		fd := row.fd
		chmod := next(t, trace, &at, forward, .Chmod, mode = file.mode, generation = generation)
		if !succeeded(t, chmod) || !testing.expect_value(t, chmod.fd, fd) {return false}
		for offset := 0; offset < len(file.bytes); {
			write := next(t, trace, &at, forward, .Write, generation = generation)
			if write == nil || !testing.expect(t, write.fd == fd && write.offset == offset &&
			                                  write.requested == len(file.bytes) - offset &&
			                                  string(write.data[:write.requested]) == file.bytes[offset:], "setup write differs") {return false}
			if write.result == -1 && write.error == EINTR {continue}
			if !testing.expect(t, write.result > 0 && write.result <= write.requested, "setup write result differs") {return false}
			offset += write.result
		}
		for op in ([?]Setup_Op{.Sync, .Full_Sync, .Close}) {
			observed := next(t, trace, &at, forward, op, generation = generation)
			if !succeeded(t, observed) || !testing.expect_value(t, observed.fd, fd) {return false}
			if op == .Full_Sync && !testing.expect_value(t, i32(observed.command), i32(51)) {return false}
		}
	}
	if at < forward {
		row := &trace.rows[at]
		return testing.expectf(t, false, "unexpected setup operation %v on %q after run.sh close",
		                       row.op, string(row.path[:row.path_len]))
	}
	return true
}

// A world that could not be set up whole yields no path to work with.
@(test)
fixture_setup_fails_closed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	outer, made := make_world(t)
	if !made {return}
	defer remove_world(outer)
	base, placed := within(outer.root, "scratch")
	if !testing.expect(t, placed && private_dir(base)) {return}
	absent, named := within(outer.root, "absent")
	if !testing.expect(t, named) {return}
	for unusable in ([]string{"", "relative", "/nul\x00byte", strings.concatenate({"/", strings.repeat("x", posix.PATH_MAX)}), absent}) {
		w, problem := build_world(unusable, context.temp_allocator)
		testing.expect(t, problem != "" && w.root == "" && w.env.home == "")
	}
	faulted := 0
	for at := 0; ; at += 1 {
		trace: Setup_Trace
		// lifetime: build_world borrows trace and fail synchronously in this iteration.
		fail := Fail_At{backing = context.temp_allocator, at = at, trace = &trace}
		w, problem := build_world(base, {fail_at_proc, &fail}, &trace)
		observed := check_setup_trace(t, base, &trace, fail.hits > 0, fail.frontier)
		if fail.hits == 0 {
			testing.expect_value(t, problem, "")
			testing.expect(t, observed, "successful setup trace was incomplete")
			remove_world(w)
			break
		}
		faulted += 1
		closed := testing.expectf(t, problem != "" && w.root == "" && w.env.home == "", "allocation %d was lost", at)
		left, listed := entry_names(base)
		if !testing.expect(t, listed && len(left) == 0) || !closed || !observed {return}
	}
	testing.expect(t, faulted >= 8, "the setup was hardly faulted")

	Row :: struct {
		root, relative: string,
	}
	for row in ([]Row{{"", "x"}, {"/", "x"}, {"relative", "x"}, {"/a", ""}, {"/a", "/b"}, {"/a", "../b"}, {"/a", "b/../c"}, {"/a", "b\x00"}}) {
		path, ok := within(row.root, row.relative)
		testing.expectf(t, !ok && path == "", "%q %q", row.root, row.relative)
	}
	path, ok := within("/a", "b/c")
	testing.expect(t, ok && path == "/a/b/c")
}

// Losing only the path of the locked read must not look like a first install.
@(test)
an_unprepared_serial_path_is_not_read_as_absent :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, ready := release_world(t)
	defer remove_world(w.world)
	if !ready {return}
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	fail := Fail_At{backing = virtual.arena_allocator(&arena), size = len(w.home_root) + 1 + len(SERIALS_NAME)}
	faults := Faults{scratch = {fail_at_proc, &fail}}
	code, diagnostic := install_release(t, w, &faults)
	testing.expect_value(t, fail.hits, 1)
	// Nothing was converted or read after the refusal.
	testing.expect_value(t, fail.later, 0)
	testing.expect_value(t, code, EXIT_FAILURE)
	testing.expect(t, strings.contains(diagnostic, "catalog serial state is unreadable"), diagnostic)
	after, _, _ := read_file(join(w.home_root, INDEX_NAME), 1 << 20)
	testing.expect_value(t, string(after), w.index)
	testing.expect_value(t, serial_file(t, w), RECORDED)
	for left in ([3]string{"installed/demo", "installed/.stage.demo", "verified-releases/demo.json"}) {
		testing.expect(t, !exists(join(w.home_root, left)), left)
	}

	retry: Faults
	code, diagnostic = install_release(t, w, &retry)
	testing.expectf(t, code == EXIT_OK, "%s", diagnostic)
	testing.expect_value(t, serial_file(t, w), `{"local":3,"other-reg":9}`)
}

@(test)
only_genuine_absence_starts_an_empty_watermark :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Row :: struct {
		recorded:  string, // empty removes the file
		code:      int,
		says, end: string,
	}
	for row in ([2]Row {
		{"", EXIT_OK, "", `{"local":3}`},
		{`{"local":9,"other-reg":9}`, EXIT_FAILURE, "older than the last accepted serial", `{"local":9,"other-reg":9}`},
	}) {
		w, ready := release_world(t)
		defer remove_world(w.world)
		if !ready {return}
		path, named := within(w.home_root, SERIALS_NAME)
		if !testing.expect(t, named && posix.unlink(cstr(path)) == .OK) {return}
		if row.recorded == "" {
			serials, known := read_serials(w.home_root)
			testing.expect(t, known && len(serials) == 0)
			_, rootless := read_serials("")
			testing.expect(t, !rootless)
		} else if !testing.expect(t, create_file(path, transmute([]u8)row.recorded, 0o600)) {
			return
		}
		faults: Faults
		code, diagnostic := install_release(t, w, &faults)
		testing.expectf(t, code == row.code, "%s", diagnostic)
		testing.expect(t, strings.contains(diagnostic, row.says), diagnostic)
		testing.expect_value(t, serial_file(t, w), row.end)
		testing.expect_value(t, exists(join(w.home_root, "installed/demo")), row.code == EXIT_OK)
	}
}

// The unlocked read of an acquisition refuses before anything is reported,
// downloaded or installed.
@(test)
a_failed_serial_preflight_fetches_and_publishes_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	publisher: Publisher
	if !publisher_make(t, &publisher) {return}
	remote := Package{"remote", "hello"}
	index := signed_index(&publisher, {remote})
	archive := release_archive(package_manifest(remote))
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !installed_again(t, w, "peer", "other", "user") || !write_config(t, w, &publisher) {return}
	home_root, rooted := store_root(w.env.home)
	if !testing.expect(t, rooted) {return}
	serials, named := within(home_root, SERIALS_NAME)
	recorded := `{"other-reg":9}`
	if !testing.expect(t, named && create_file(serials, transmute([]u8)recorded, 0o600)) {return}

	for argv in ([2][]string{{"download", "remote", "--dry-run"}, {"download", "remote"}}) {
		fail := Fail_At{backing = context.temp_allocator, size = len(home_root) + 1 + len(SERIALS_NAME)}
		faults := Faults{catalog_index = index, catalog_archive = archive, scratch = {fail_at_proc, &fail}}
		result := run_plugin(argv, fixture_env(w, &faults), context.temp_allocator)
		testing.expect_value(t, fail.hits, 1)
		testing.expect_value(t, result.code, EXIT_FAILURE)
		testing.expect_value(t, result.out, "")
		testing.expect(t, strings.contains(result.diagnostic, "catalog serial state is unreadable"), result.diagnostic)
		testing.expect_value(t, faults.archive_fetches, 0)
		testing.expect(t, !exists(join(home_root, "installed/remote")))
		data, _, status := read_file(serials, 1 << 20)
		testing.expect(t, status == .Ok && string(data) == recorded)
	}

	healthy := Faults{catalog_index = index, catalog_archive = archive}
	result := run_plugin({"download", "remote"}, fixture_env(w, &healthy), context.temp_allocator)
	testing.expectf(t, result.code == EXIT_OK, "%s", result.diagnostic)
	testing.expect_value(t, healthy.archive_fetches, 1)
	data, _, status := read_file(serials, 1 << 20)
	testing.expect(t, status == .Ok && string(data) == `{"local":1,"other-reg":9}`)
}

// A fixture that has no bytes for a request refuses it. The configured address
// is a loopback port, so a lost refusal could not leave this machine either.
@(test)
the_in_memory_fixture_never_reaches_transport :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	publisher: Publisher
	if !publisher_make(t, &publisher) {return}
	index := signed_index(&publisher, {{"remote", "hello"}})
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !write_config(t, w, &publisher) {return}

	unindexed: Faults
	result := run_plugin({"exec", "hello"}, fixture_env(w, &unindexed), context.temp_allocator)
	testing.expect_value(t, result.code, EXIT_FAILURE)
	testing.expect(t, strings.contains(result.diagnostic, "no in-memory index"), result.diagnostic)
	testing.expect(t, unindexed.fetches == 1 && unindexed.transports == 0 && unindexed.launches == 0)

	unarchived := Faults{catalog_index = index}
	result = run_plugin({"exec", "hello"}, fixture_env(w, &unarchived), context.temp_allocator)
	testing.expect_value(t, result.code, EXIT_FAILURE)
	testing.expect(t, strings.contains(result.diagnostic, "no in-memory archive"), result.diagnostic)
	testing.expect(t, unarchived.archive_fetches == 1 && unarchived.transports == 0 && unarchived.launches == 0)
	installed_path, placed := within(w.env.home, ".noko/plugins/installed/remote")
	testing.expect(t, placed && !exists(installed_path))
}

// The locked root holds a peer and the plugin, so reading it as empty would
// replace the installed tree.
@(test)
a_failed_lookup_of_the_locked_root_is_not_an_empty_store :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !installed_again(t, w, "peer", "other", "user") || !installed(t, w) {return}
	home_root, rooted := store_root(w.env.home)
	source, placed := within(w.root, "source")
	if !testing.expect(t, rooted && placed) {return}
	index := join(home_root, INDEX_NAME)
	before, _, indexed := read_file(index, 1 << 20)
	tree, found := identity_of(join(home_root, "installed/demo"))
	if !testing.expect(t, indexed == .Ok && found) {return}

	Row :: struct {
		io:          bool,
		allocation: int, // of the lookup's names: the C name, then the index path
	}
	for row in ([3]Row{{true, -1}, {false, 0}, {false, 1}}) {
		fail := Fail_At{backing = context.temp_allocator, at = row.allocation}
		faults := Faults{locked_root = {io = row.io}}
		if !row.io {faults.locked_root.names = {fail_at_proc, &fail}}
		result := run_node_install({"demo", "--source", source}, fixture_env(w, &faults), context.temp_allocator)
		testing.expect_value(t, fail.hits, 0 if row.io else 1)
		testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, UNSAFE_STORE), "%v: %s", row, result.diagnostic)
		after, _, _ := read_file(index, 1 << 20)
		testing.expect_value(t, string(after), string(before))
		now, present := identity_of(join(home_root, "installed/demo"))
		testing.expect(t, present && now == tree, "the installed tree was replaced")
	}
	expect(t, run_node_install({"demo", "--source", source}, w.env, context.temp_allocator), EXIT_FAILURE, "already installed")

	// A store that is really absent is still empty, not unsafe.
	nowhere, named := within(w.root, "nowhere/.noko/plugins")
	if !testing.expect(t, named) {return}
	store, loaded := load_store(nowhere)
	testing.expect(t, loaded && !store.present)
	_, lost := load_store(nowhere, {io = true})
	testing.expect(t, !lost)
}

@(private = "file")
Recorded :: struct {
	creates, moves: int,
	first, second:  string,
}

@(private = "file")
refuse_create :: proc(data: rawptr, name: cstring) -> bool {
	r := (^Recorded)(data)
	r.creates += 1
	r.first = strings.clone(string(name), context.temp_allocator)
	return false
}

@(private = "file")
refuse_move :: proc(data: rawptr, from, to: cstring) -> bool {
	r := (^Recorded)(data)
	r.moves += 1
	r.first = strings.clone(string(from), context.temp_allocator)
	r.second = strings.clone(string(to), context.temp_allocator)
	return false
}

// The interference of the capture cases never leaves its holder.
@(test)
holder_interference_stays_in_the_fixture :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	base, placed := within(w.root, "probe")
	if !testing.expect(t, placed && private_dir(base)) {return}
	holder, named := within(base, ".discard.one")
	second, also := within(base, ".discard.two")
	if !testing.expect(t, named && also) {return}
	refusing :: proc(r: ^Recorded) -> Holder_Effects {return {r, refuse_create, refuse_move}}

	for what in ([2]Capture_Case{.Holder_Not_Empty, .Object_Lost}) {
		seen: Recorded
		// No holder at all.
		testing.expect(t, !disturb_holder(what, base, refusing(&seen)))
		if !testing.expect(t, private_dir(holder)) {return}
		// A listing that cannot be read.
		if !testing.expect(t, posix.chmod(cstr(base), {}) == .OK) {return}
		testing.expect(t, !disturb_holder(what, base, refusing(&seen)))
		if !testing.expect(t, posix.chmod(cstr(base), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
		// Two holders.
		if !testing.expect(t, private_dir(second)) {return}
		testing.expect(t, !disturb_holder(what, base, refusing(&seen)))
		if !testing.expect(t, posix.rmdir(cstr(second)) == .OK) {return}
		// Each path preparation lost in turn.
		faulted := 0
		for at := 0; ; at += 1 {
			fail := Fail_At{backing = context.temp_allocator, at = at}
			ran := disturb_holder(what, base, refusing(&seen), {fail_at_proc, &fail})
			testing.expect(t, !ran)
			if fail.hits == 0 {break}
			faulted += 1
			testing.expect_value(t, seen.creates + seen.moves, 0)
		}
		testing.expect(t, faulted >= 3, "the preparation was hardly faulted")
		// The final C copy alone is refused: its size is the path and its end.
		if what == .Holder_Not_Empty {
			refused: Recorded
			last := Fail_At{backing = context.temp_allocator, at = -1, size = len(join(holder, "kept")) + 1}
			testing.expect(t, !disturb_holder(what, base, refusing(&refused), {fail_at_proc, &last}))
			testing.expect_value(t, last.hits, 1)
			testing.expect_value(t, last.later, 0)
			testing.expect_value(t, refused.creates + refused.moves, 0)
		}
		// The healthy call makes the one intended operation inside the fixture.
		if what == .Holder_Not_Empty {
			testing.expect(t, seen.creates == 1 && seen.moves == 0)
			testing.expect_value(t, seen.first, join(holder, "kept"))
		} else {
			testing.expect(t, seen.creates == 0 && seen.moves == 1)
			testing.expect_value(t, seen.first, join(holder, "object"))
			testing.expect_value(t, seen.second, join(base, "moved-away"))
		}
		if !testing.expect(t, posix.rmdir(cstr(holder)) == .OK) {return}
	}
}

// Counts the removals that were asked for and performs none.
@(private = "file")
record_removal :: proc(data: rawptr, _: string) -> bool {
	(^int)(data)^ += 1
	return true
}

// The installed folder, the stage name, both trees, the sidecar folder, file
// name and path, and the two C copies.
@(private = "file")
PREPARATIONS :: 9

@(test)
debris_removal_waits_for_every_prepared_path :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !installed_again(t, w, "peer", "other", "user") || !installed_again(t, w, "third-source", "third", "user") {return}
	home_root, rooted := store_root(w.env.home)
	source, placed := within(w.root, "source")
	if !testing.expect(t, rooted && placed) {return}
	index := join(home_root, INDEX_NAME)
	before, _, indexed := read_file(index, 1 << 20)
	peers := [2]string{join(home_root, "installed/other"), join(home_root, "installed/third")}
	first, has_first := identity_of(peers[0])
	third, has_third := identity_of(peers[1])
	// What an interrupted install left behind.
	stage := join(home_root, "installed/.stage.demo")
	if !testing.expect(t, indexed == .Ok && has_first && has_third && private_dir(stage)) {return}
	if !testing.expect(t, create_file(join(stage, "junk"), transmute([]u8)string(SENTINEL), 0o600)) {return}

	removals := 0
	for at in 0 ..< PREPARATIONS {
		fail := Fail_At{backing = context.temp_allocator, at = at}
		faults := Faults{paths = {fail_at_proc, &fail}, removal = {&removals, record_removal}}
		result := run_node_install({"demo", "--source", source}, fixture_env(w, &faults), context.temp_allocator)
		testing.expect_value(t, fail.hits, 1)
		testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, "cannot be prepared"), "%d: %s", at, result.diagnostic)
		testing.expect_value(t, removals, 0)
		after, _, _ := read_file(index, 1 << 20)
		testing.expect_value(t, string(after), string(before))
		now_first, _ := identity_of(peers[0])
		now_third, _ := identity_of(peers[1])
		testing.expect(t, now_first == first && now_third == third)
		testing.expect(t, exists(join(stage, "junk")) && !exists(join(home_root, "installed/demo")))
	}

	counted := Fail_At{backing = context.temp_allocator, at = -1}
	healthy := Faults{paths = {fail_at_proc, &counted}}
	result := run_node_install({"demo", "--source", source}, fixture_env(w, &healthy), context.temp_allocator)
	testing.expectf(t, result.code == EXIT_OK, "%s", result.diagnostic)
	// Every preparation was one of the rows above.
	testing.expect_value(t, counted.seen, PREPARATIONS)
	testing.expect(t, !exists(stage) && !exists(join(home_root, "installed/demo/junk")))
	testing.expect(t, exists(join(home_root, "installed/demo/run.sh")))
	now_first, _ := identity_of(peers[0])
	now_third, _ := identity_of(peers[1])
	testing.expect(t, now_first == first && now_third == third)
}

@(private = "file")
OPTIONAL :: "optional bytes\x00\xff"

// A source with a nested folder: eight files before an optional one, which is
// therefore the ninth collected and the one a second list growth would carry.
@(private = "file")
nested_world :: proc(t: ^testing.T) -> (w: World, source: string, ready: bool) {
	w = make_world(t) or_return
	placed: bool
	source, placed = within(w.root, "source")
	nested, named := within(w.root, "source/nested")
	if !testing.expect(t, placed && named && private_dir(nested)) {return}
	for i in 0 ..< 8 {
		filler := fmt.tprintf("%s/f%02d", nested, i)
		if !testing.expect(t, create_file(filler, transmute([]u8)filler, 0o600)) {return}
	}
	if !testing.expect(t, create_file(join(nested, "optional.dat"), transmute([]u8)string(OPTIONAL), 0o600)) {return}
	return w, source, true
}

// Counts what a walk holds and fills what it releases, so that a retained
// result that borrowed it would read as something else.
@(private = "file")
Live :: struct {
	sizes: map[rawptr]int,
	peak:  int,
}

@(private = "file")
live_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	live := (^Live)(data)
	heap := runtime.heap_allocator()
	#partial switch mode {
	case .Free:
		if held, known := live.sizes[old_memory]; known {
			mem.set(old_memory, 0xaa, held)
			delete_key(&live.sizes, old_memory)
		}
	}
	out, error := heap.procedure(heap.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if error == nil && len(out) > 0 {
			if old_memory != nil {delete_key(&live.sizes, old_memory)}
			live.sizes[raw_data(out)] = size
			live.peak = max(live.peak, len(live.sizes))
		}
	}
	return out, error
}

// Empty branches add to what is visited, not to what is held.
@(private = "file")
a_walk_holds_only_its_active_directories :: proc(t: ^testing.T) {
	BRANCHES :: 20
	w, source, ready := nested_world(t)
	if !ready {return}
	defer remove_world(w)
	wanted, read := read_tree(source)
	if !testing.expect(t, read) {return}
	branches, named := within(w.root, "source/branches")
	if !testing.expect(t, named && private_dir(branches)) {return}
	for i in 0 ..< BRANCHES {
		branch := fmt.tprintf("%s/b%02d", branches, i)
		if !testing.expect(t, private_dir(branch)) {return}
		for j in 0 ..< BRANCHES {
			if !testing.expect(t, private_dir(fmt.tprintf("%s/e%02d", branch, j))) {return}
		}
	}
	live := Live{sizes = make(map[rawptr]int, runtime.heap_allocator())}
	defer delete(live.sizes)
	walk := Walk{names = {live_proc, &live}}
	got, walked := read_tree(source, &walk)
	if !testing.expect(t, walked) {return}
	testing.expect_value(t, len(live.sizes), 0)
	// The two wide listings and a few paths per level; 420 directories were visited.
	testing.expectf(t, live.peak > BRANCHES && live.peak < 2 * BRANCHES + 60, "peak %d", live.peak)
	if !testing.expect_value(t, len(got), len(wanted)) {return}
	for file, i in got {
		testing.expect_value(t, file.path, wanted[i].path)
		testing.expect_value(t, string(file.data), string(wanted[i].data))
	}
	walks_an_open_directory(t, w, source, wanted, &live, BRANCHES)
}

// The descriptor walk a reconciliation uses holds the same, whether it
// finishes or refuses.
@(private = "file")
walks_an_open_directory :: proc(t: ^testing.T, w: World, source: string, wanted: []Tree_File, live: ^Live, branches: int) {
	root, resolved := canonical(source)
	if !testing.expect(t, resolved) {return}
	folder, opened := open_bound_dir(root)
	if !testing.expect(t, opened) {return}
	defer posix.close(folder)
	for refused in ([2]bool{false, true}) {
		if refused {
			link, named := within(w.root, "source/branches/b07/e07/link")
			if !testing.expect(t, named && posix.symlink("/etc/hosts", cstr(link)) == .OK) {return}
		}
		live.peak = 0
		files := make([dynamic]Tree_File)
		total := 0
		walked := collect_at(folder, "", 0, &files, &total, {live_proc, live})
		testing.expect_value(t, walked, !refused)
		testing.expect_value(t, len(live.sizes), 0)
		testing.expectf(t, live.peak > branches && live.peak < 2 * branches + 60, "peak %d", live.peak)
		if refused {continue}
		if !testing.expect_value(t, len(files), len(wanted)) {return}
		// Listings are sorted per directory and the source walk likewise.
		for file, i in files {
			testing.expect_value(t, file.path, wanted[i].path)
			testing.expect_value(t, string(file.data), string(wanted[i].data))
		}
		got, got_ok := tree_digest(files[:])
		want, want_ok := tree_digest(wanted)
		testing.expect(t, got_ok && want_ok && got == want)
	}
}

@(private = "file")
installs_whole_tree :: proc(t: ^testing.T, w: World, source: string) {
	home_root, rooted := store_root(w.env.home)
	if !testing.expect(t, rooted) {return}
	wanted, read_source := read_tree(source)
	got, read_installed := read_tree(join(home_root, "installed/demo"))
	if !testing.expect(t, read_source && read_installed) {return}
	testing.expect_value(t, len(got), 11)
	if !testing.expect_value(t, len(got), len(wanted)) {return}
	optional := false
	for file, i in got {
		testing.expect_value(t, file.path, wanted[i].path)
		testing.expect_value(t, file.executable, wanted[i].executable)
		testing.expect_value(t, string(file.data), string(wanted[i].data))
		if file.path == "nested/optional.dat" {optional = string(file.data) == OPTIONAL}
	}
	testing.expect(t, optional, "the optional resource is not whole")
}

@(private = "file")
refused_source :: proc(t: ^testing.T, w: World, source: string, faults: ^Faults) {
	result := run_node_install({"demo", "--source", source}, fixture_env(w, faults), context.temp_allocator)
	testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, "plugin source is unsafe or too large"), "%s", result.diagnostic)
	installed_tree, placed := within(w.env.home, ".noko/plugins/installed/demo")
	index, named := within(w.env.home, ".noko/plugins/registry.json")
	testing.expect(t, placed && named && !exists(installed_tree) && !exists(index))
}

@(test)
an_incomplete_source_tree_is_never_installed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// Listings, name copies and paths; then the collected files.
	for files in ([2]bool{false, true}) {
		w, source, ready := nested_world(t)
		if !ready {return}
		defer remove_world(w)
		faulted := 0
		for at := 0; ; at += 1 {
			fail := Fail_At{backing = context.temp_allocator, at = at}
			faults: Faults
			if files {faults.walk.files = {fail_at_proc, &fail}} else {faults.walk.names = {fail_at_proc, &fail}}
			if at > 1000 {testing.fail_now(t, "the walk does not end")}
			result := run_node_install({"demo", "--source", source}, fixture_env(w, &faults), context.temp_allocator)
			if fail.hits == 0 {
				testing.expectf(t, result.code == EXIT_OK, "%s", result.diagnostic)
				break
			}
			faulted += 1
			// A tree that was published over a lost entry ends the row.
			if !testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, "plugin source is unsafe or too large"), "%d: %s", at, result.diagnostic) {return}
			installed_tree, placed := within(w.env.home, ".noko/plugins/installed/demo")
			testing.expect(t, placed && !exists(installed_tree))
		}
		testing.expect(t, faulted >= (2 if files else 20))
		installs_whole_tree(t, w, source)
	}

	a_walk_holds_only_its_active_directories(t)

	// A directory read that fails after any prefix, the end included.
	w, source, ready := nested_world(t)
	if !ready {return}
	defer remove_world(w)
	closing := Faults{walk = {close_fails = true}}
	refused_source(t, w, source, &closing)
	failed := 0
	for at := 1; at < 1000; at += 1 {
		faults := Faults{walk = {eio_at = at}}
		result := run_node_install({"demo", "--source", source}, fixture_env(w, &faults), context.temp_allocator)
		if faults.walk.reads < at {
			testing.expectf(t, result.code == EXIT_OK, "%s", result.diagnostic)
			break
		}
		failed += 1
		testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, "plugin source is unsafe"), "%d: %s", at, result.diagnostic)
		if result.code == EXIT_OK {return}
	}
	// Both folders' entries, their dot entries and their ends.
	testing.expect(t, failed >= 17)
	installs_whole_tree(t, w, source)
}

@(test)
a_serial_that_cannot_be_staged_installs_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for project in ([2]bool{false, true}) {
		for step in ([4]Create_Fault{.Create, .Write, .Sync, .Close}) {
			w, ready := release_world(t)
			defer remove_world(w.world)
			if !ready {return}
			target := w.home_root
			if project {
				rooted: bool
				target, rooted = store_root(w.world.env.cwd)
				if !testing.expect(t, rooted) {return}
			}
			index := join(target, INDEX_NAME)
			before, _, existed := read_file(index, 1 << 20)
			faults := Faults{serial_stage = step}
			code, diagnostic := install_release(t, w, &faults, target)
			testing.expect_value(t, code, EXIT_FAILURE)
			testing.expect(t, strings.contains(diagnostic, "cannot be staged; nothing was installed"), diagnostic)
			after, _, remains := read_file(index, 1 << 20)
			testing.expect_value(t, remains, existed)
			testing.expect_value(t, string(after), string(before))
			testing.expect_value(t, serial_file(t, w), RECORDED)
			for left in ([3]string{"installed/demo", "installed/.stage.demo", "verified-releases/demo.json"}) {
				testing.expect(t, !exists(join(target, left)), left)
			}
			no_serial_stage(t, w.home_root)

			retry: Faults
			code, diagnostic = install_release(t, w, &retry, target)
			testing.expectf(t, code == EXIT_OK, "%s", diagnostic)
			testing.expect_value(t, serial_file(t, w), `{"local":3,"other-reg":9}`)
			testing.expect(t, exists(join(target, "installed/demo/run.sh")))
			testing.expect_value(t, exists(join(target, "verified-releases/demo.json")), !project)
			no_serial_stage(t, w.home_root)
		}
	}
}

// Another writer takes the serial stage out of its holder at one point, and may
// put its own file under the same name. The original is kept, so that the
// replacement cannot reuse its inode. With a destination the stage stays and
// the other writer only takes that name in the holder.
@(private = "file")
Serial_Rival :: struct {
	point:             Install_Point,
	remove_only:       bool,
	destination:       string,
	home_root:         string,
	prefix:            string, // of the holder; empty is the serial's
	hits:              int,
	failed:            bool,
	holder:            string,
	original, planted: Object_Id,
}

@(private = "file")
FOREIGN_SERIAL :: "{}"

@(private = "file")
serial_rival_at :: proc(data: rawptr, point: Install_Point) {
	r := (^Serial_Rival)(data)
	if point != r.point {return}
	r.hits += 1
	r.failed = true
	names, listed := entry_names(r.home_root)
	if !listed {return}
	for name in names {
		if !strings.has_prefix(name, r.prefix != "" ? r.prefix : ".serial.") {continue}
		if r.holder != "" {return}
		placed: bool
		r.holder, placed = within(r.home_root, name)
		if !placed {return}
	}
	stage, staged := within(r.holder, "stage")
	saved, kept := within(r.home_root, "saved-serial")
	if !staged || !kept {return}
	found: bool
	if r.destination != "" {
		// The stage may not exist yet when its own name is the one taken.
		r.original, _ = identity_of(stage)
		occupied, inside := within(r.holder, r.destination)
		if !inside || !create_file(occupied, transmute([]u8)string(FOREIGN_SERIAL), 0o600) {return}
		r.planted, found = identity_of(occupied)
		r.failed = !found
		return
	}
	r.original, found = identity_of(stage)
	if !found {return}
	if posix.rename(cstr(stage), cstr(saved)) != 0 {return}
	if !r.remove_only {
		if !create_file(stage, transmute([]u8)string(FOREIGN_SERIAL), 0o600) {return}
		r.planted, found = identity_of(stage)
		if !found {return}
	}
	r.failed = false
}

@(private = "file")
scope_root :: proc(t: ^testing.T, w: Release_World, project: bool) -> (string, bool) {
	if !project {return w.home_root, true}
	target, rooted := store_root(w.world.env.cwd)
	return target, testing.expect(t, rooted)
}

@(test)
a_substituted_serial_stage_is_never_published :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Row :: struct {
		point:        Install_Point,
		step:         Create_Fault,
		index_rename: bool,
		says:         string,
	}
	rows := [4]Row {
		{.Before_Index, .None, false, "the staged catalog serial was lost or replaced"},
		{.Serial_Opened, .Write, false, "cannot be staged; nothing was installed"},
		{.Serial_Opened, .Close, false, "cannot be staged; nothing was installed"},
		{.Serial_Cleanup, .None, true, "publishing the plugin record failed"},
	}
	for project in ([2]bool{false, true}) {
		for row in rows {
			w, ready := release_world(t)
			defer remove_world(w.world)
			if !ready {return}
			target, rooted := scope_root(t, w, project)
			if !rooted {return}
			index := join(target, INDEX_NAME)
			before, _, existed := read_file(index, 1 << 20)
			peer, found := identity_of(join(w.home_root, "installed/other"))
			if !testing.expect(t, found) {return}
			rival := Serial_Rival{point = row.point, home_root = w.home_root}
			faults := Faults {
				serial_stage = row.step,
				index_rename = row.index_rename,
				at           = serial_rival_at,
				data         = &rival,
			}
			code, diagnostic := install_release(t, w, &faults, target)
			testing.expect_value(t, code, EXIT_FAILURE)
			testing.expect(t, rival.hits == 1 && !rival.failed, diagnostic)
			testing.expect(t, strings.contains(diagnostic, row.says), diagnostic)
			after, _, remains := read_file(index, 1 << 20)
			testing.expect_value(t, remains, existed)
			testing.expect_value(t, string(after), string(before))
			testing.expect_value(t, serial_file(t, w), RECORDED)
			now, present := identity_of(join(w.home_root, "installed/other"))
			testing.expect(t, present && now == peer)
			for left in ([3]string{"installed/demo", "installed/.stage.demo", "verified-releases/demo.json"}) {
				testing.expect(t, !exists(join(target, left)), left)
			}
			// Abandonment had already captured the other writer's file.
			kept := join(rival.holder, "drop" if row.point == .Serial_Cleanup else "stage")
			held, there := identity_of(kept)
			testing.expect(t, there && held == rival.planted, diagnostic)
			testing.expect(t, holds(kept, FOREIGN_SERIAL), diagnostic)
			testing.expect(t, strings.contains(diagnostic, kept), diagnostic)
			saved, original := identity_of(join(w.home_root, "saved-serial"))
			testing.expect(t, original && saved == rival.original)
		}
	}
}

@(test)
a_serial_lost_after_publication_keeps_the_plugin :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for project in ([2]bool{false, true}) {
		for remove_only in ([2]bool{false, true}) {
			w, ready := release_world(t)
			defer remove_world(w.world)
			if !ready {return}
			target, rooted := scope_root(t, w, project)
			if !rooted {return}
			rival := Serial_Rival{point = .Serial_Published, remove_only = remove_only, home_root = w.home_root}
			faults := Faults{at = serial_rival_at, data = &rival}
			code, diagnostic := install_release(t, w, &faults, target)
			testing.expect_value(t, code, EXIT_FAILURE)
			testing.expect(t, rival.hits == 1 && !rival.failed, diagnostic)
			testing.expect(t, strings.contains(diagnostic, "could not be confirmed; the plugin is kept"), diagnostic)
			testing.expect(t, !strings.contains(diagnostic, "serial is unchanged"), diagnostic)
			testing.expect(t, !strings.contains(diagnostic, "not confirmed durable"), diagnostic)
			testing.expect_value(t, serial_file(t, w), RECORDED)
			store, loaded := load_store(target)
			testing.expect(t, loaded)
			_, named := find_record(&store, "demo")
			testing.expect(t, named)
			testing.expect(t, exists(join(target, "installed/demo/run.sh")))
			testing.expect_value(t, exists(join(target, "verified-releases/demo.json")), !project)
			if remove_only {
				no_serial_stage(t, w.home_root)
			} else {
				kept := join(rival.holder, "stage")
				held, there := identity_of(kept)
				testing.expect(t, there && held == rival.planted, diagnostic)
				testing.expect(t, holds(kept, FOREIGN_SERIAL), diagnostic)
				testing.expect(t, strings.contains(diagnostic, kept), diagnostic)
			}
		}
	}
}

@(test)
a_serial_capture_never_replaces_its_destination :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Row :: struct {
		point:        Install_Point,
		destination:  string,
		index_rename: bool,
		says:         string,
	}
	// The transfer capture after the publication, then the removal capture
	// after a refused one.
	rows := [2]Row {
		{.Serial_Published, "commit", false, "recording the catalog serial failed; the plugin is kept"},
		{.Serial_Cleanup, "drop", true, "publishing the plugin record failed"},
	}
	for project in ([2]bool{false, true}) {
		for row in rows {
			w, ready := release_world(t)
			defer remove_world(w.world)
			if !ready {return}
			target, rooted := scope_root(t, w, project)
			if !rooted {return}
			index := join(target, INDEX_NAME)
			before, _, existed := read_file(index, 1 << 20)
			peer, found := identity_of(join(w.home_root, "installed/other"))
			if !testing.expect(t, found) {return}
			rival := Serial_Rival{point = row.point, destination = row.destination, home_root = w.home_root}
			faults := Faults{index_rename = row.index_rename, at = serial_rival_at, data = &rival}
			code, diagnostic := install_release(t, w, &faults, target)
			testing.expect_value(t, code, EXIT_FAILURE)
			testing.expect(t, rival.hits == 1 && !rival.failed, diagnostic)
			testing.expect(t, strings.contains(diagnostic, row.says), diagnostic)

			occupied := join(rival.holder, row.destination)
			held, there := identity_of(occupied)
			testing.expect(t, there && held == rival.planted, diagnostic)
			testing.expect(t, holds(occupied, FOREIGN_SERIAL), diagnostic)
			testing.expect(t, strings.contains(diagnostic, occupied), diagnostic)
			testing.expect_value(t, serial_file(t, w), RECORDED)
			now, present := identity_of(join(w.home_root, "installed/other"))
			testing.expect(t, present && now == peer)

			stage := join(rival.holder, "stage")
			if row.index_rename {
				after, _, remains := read_file(index, 1 << 20)
				testing.expect_value(t, remains, existed)
				testing.expect_value(t, string(after), string(before))
				for left in ([3]string{"installed/demo", "installed/.stage.demo", "verified-releases/demo.json"}) {
					testing.expect(t, !exists(join(target, left)), left)
				}
				kept, remaining := identity_of(stage)
				testing.expect(t, remaining && kept == rival.original, diagnostic)
				testing.expect(t, strings.contains(diagnostic, stage), diagnostic)
			} else {
				store, loaded := load_store(target)
				testing.expect(t, loaded)
				_, named := find_record(&store, "demo")
				testing.expect(t, named)
				testing.expect(t, exists(join(target, "installed/demo/run.sh")))
				testing.expect_value(t, exists(join(target, "verified-releases/demo.json")), !project)
				// The proven stage was removed; only the other writer's file is left.
				testing.expect(t, !exists(stage) && !exists(join(rival.holder, "drop")))
			}
		}
	}
}

// The index and the sidecar are staged like the serial: another writer's file at
// a stage name, or in place of the stage, is kept and never published.
@(test)
a_foreign_file_at_a_stage_is_never_removed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Row :: struct {
		point:    Install_Point,
		occupy:   bool, // take the stage name before it is created
		step:     Create_Fault,
		rename:   bool, // refuse the transfer
	}
	rows := [4]Row {
		{.Index_Holder, true, .None, false},
		{.Index_Opened, false, .Write, false},
		{.Index_Opened, false, .Close, false},
		{.Index_Opened, false, .None, true},
	}
	for sidecar in ([2]bool{false, true}) {
		for row in rows {
			w, ready := release_world(t)
			defer remove_world(w.world)
			if !ready {return}
			index := join(w.home_root, INDEX_NAME)
			before, _, existed := read_file(index, 1 << 20)
			folder := sidecar ? join(w.home_root, "verified-releases") : w.home_root
			// A name an earlier build staged under. It is not this install's.
			leaf := sidecar ? ".demo.json.stage." : ".registry.json.stage."
			old := join(folder, strings.concatenate({leaf, process_name()}))
			if !testing.expect(t, create_file(old, transmute([]u8)string(FOREIGN_SERIAL), 0o600)) {return}
			old_id, found := identity_of(old)
			if !testing.expect(t, found) {return}
			point := row.point
			if sidecar {point = row.occupy ? .Sidecar_Holder : .Sidecar_Opened}
			rival := Serial_Rival {
				point       = point,
				destination = row.occupy ? "stage" : "",
				home_root   = folder,
				prefix      = sidecar ? ".sidecar." : ".index.",
			}
			faults := Faults{at = serial_rival_at, data = &rival}
			if sidecar {
				faults.sidecar_stage, faults.sidecar_rename = row.step, row.rename
			} else {
				faults.index_stage, faults.index_rename = row.step, row.rename
			}
			code, diagnostic := install_release(t, w, &faults, w.home_root)
			testing.expect_value(t, code, EXIT_FAILURE)
			testing.expect(t, rival.hits == 1 && !rival.failed, diagnostic)

			kept := join(rival.holder, "stage")
			held, there := identity_of(kept)
			testing.expect(t, there && held == rival.planted, diagnostic)
			testing.expect(t, holds(kept, FOREIGN_SERIAL), diagnostic)
			testing.expect(t, strings.contains(diagnostic, kept), diagnostic)
			if !row.occupy {
				saved, original := identity_of(join(folder, "saved-serial"))
				testing.expect(t, original && saved == rival.original)
			}
			now, present := identity_of(old)
			testing.expect(t, present && now == old_id && holds(old, FOREIGN_SERIAL))
			after, _, remains := read_file(index, 1 << 20)
			testing.expect_value(t, remains, existed)
			testing.expect_value(t, string(after), string(before))
			testing.expect_value(t, serial_file(t, w), RECORDED)
			for left in ([3]string{"installed/demo", "installed/.stage.demo", "verified-releases/demo.json"}) {
				testing.expect(t, !exists(join(w.home_root, left)), left)
			}
			no_serial_stage(t, w.home_root)

			retry: Faults
			code, diagnostic = install_release(t, w, &retry, w.home_root)
			testing.expectf(t, code == EXIT_OK, "%s", diagnostic)
			testing.expect_value(t, serial_file(t, w), `{"local":3,"other-reg":9}`)
			testing.expect(t, exists(join(w.home_root, "installed/demo/run.sh")))
			testing.expect(t, exists(join(w.home_root, "verified-releases/demo.json")))
			// The other writer's files are still where they were.
			testing.expect(t, holds(kept, FOREIGN_SERIAL) && holds(old, FOREIGN_SERIAL))
		}
	}
}

@(private = "file")
no_serial_stage :: proc(t: ^testing.T, home_root: string, loc := #caller_location) {
	names, listed := entry_names(home_root)
	testing.expect(t, listed, loc = loc)
	for name in names {
		testing.expect(t, !strings.has_prefix(name, ".serial."), name, loc = loc)
	}
}

@(test)
a_lost_release_name_stops_the_discovery :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	publisher: Publisher
	if !publisher_make(t, &publisher) {return}
	remote := Package{"remote", "hello"}
	extra := Package{"extra", "other"}
	twin := Package{"twin", "hello"}
	three := signed_index(&publisher, {remote, extra, twin})
	two := signed_index(&publisher, {extra, remote})
	w, made := make_world(t)
	if !made {return}
	defer remove_world(w)
	if !write_config(t, w, &publisher) {return}

	// The first matching name is lost once. The other match's archive is at
	// hand, so a shortened list would install and launch it.
	fail := Fail_At{backing = context.temp_allocator, at = 0}
	lost := Faults{catalog_index = three, catalog_archive = release_archive(package_manifest(twin)), catalog_names = {fail_at_proc, &fail}}
	if !balanced(t, w, {"exec", "hello"}, &lost, EXIT_FAILURE, LOOKUP_FAILED, 0) {return}
	testing.expect_value(t, fail.hits, 1)
	testing.expect(t, lost.archive_fetches == 0 && lost.launches == 0)
	for id in ([2]string{".noko/plugins/installed/remote", ".noko/plugins/installed/twin"}) {
		path, placed := within(w.env.home, id)
		testing.expect(t, placed && !exists(path), id)
	}

	ambiguous := Faults{catalog_index = three}
	if !balanced(t, w, {"exec", "hello"}, &ambiguous, EXIT_FAILURE, px.launch_refusal_text(.Ambiguous), 6) {return}
	// Every allocation of either reader of either match, one at a time. The
	// other match is readable and its archive is at hand. The candidate before
	// twin is held while twin is read and must be released.
	for candidate in ([2]int{1, 3}) {
		for manifest in ([2]bool{false, true}) {
			fired := 0
			for at := 1; ; at += 1 {
				if at > 10_000 {testing.fail_now(t, "the reader does not end")}
				short := Faults{catalog_index = three, catalog_archive = release_archive(package_manifest(twin)), lost_offer = candidate}
				if manifest {short.lost_manifest_at = at} else {short.lost_release_at = at}
				result := run_plugin({"exec", "hello"}, fixture_env(w, &short), context.temp_allocator)
				if strings.contains(result.diagnostic, px.launch_refusal_text(.Ambiguous)) {break}
				fired += 1
				testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, LOOKUP_FAILED), "offer %d, manifest %v, %d: %s", candidate, manifest, at, result.diagnostic)
				testing.expect_value(t, short.acquired, candidate == 1 ? 0 : 4)
				testing.expect_value(t, short.released, short.acquired)
				testing.expect(t, short.archive_fetches == 0 && short.launches == 0 && short.transports == 0)
				for id in ([2]string{".noko/plugins/installed/remote", ".noko/plugins/installed/twin"}) {
					path, placed := within(w.env.home, id)
					if !testing.expect(t, placed && !exists(path), id) {return}
				}
			}
			// The arena and its start at the least, then what the reader builds.
			testing.expect(t, fired > 2)
		}
	}

	// An HTTPS archive of a loopback catalog is served by a mirror address that
	// is built here. Without it either match is unread, not refused.
	mirrored := signed_index(&publisher, {remote, extra, twin}, "https://downloads.example.test")
	whole := Faults{catalog_index = mirrored}
	if !balanced(t, w, {"exec", "hello"}, &whole, EXIT_FAILURE, px.launch_refusal_text(.Ambiguous), 6) {return}
	for candidate in ([2]int{1, 3}) {
		refusal := Fail_At{backing = context.temp_allocator, at = 0}
		short := Faults{catalog_index = mirrored, catalog_archive = release_archive(package_manifest(twin)), lost_offer = candidate, lost_mirror = {fail_at_proc, &refusal}}
		if !balanced(t, w, {"exec", "hello"}, &short, EXIT_FAILURE, LOOKUP_FAILED, candidate == 1 ? 0 : 4) {return}
		testing.expect_value(t, refusal.hits, 1)
		testing.expect(t, short.archive_fetches == 0 && short.launches == 0)
		for id in ([2]string{".noko/plugins/installed/remote", ".noko/plugins/installed/twin"}) {
			path, placed := within(w.env.home, id)
			testing.expect(t, placed && !exists(path), id)
		}
	}

	single := Faults{catalog_index = two, catalog_archive = release_archive(package_manifest(remote))}
	if !balanced(t, w, {"exec", "hello"}, &single, 7, "", 5) {return}
	testing.expect_value(t, single.launches, 1)

	// An installed manifest that could not be read is not one that lacks the command.
	unread := Faults{catalog_index = two, lost_admission = 1, lost_manifest_at = 1}
	if !balanced(t, w, {"exec", "hello"}, &unread, EXIT_FAILURE, LOOKUP_FAILED, 0) {return}
	testing.expect(t, unread.fetches == 0 && unread.launches == 0)
}

// Replaces the installed plugin with another one of the same name between its
// publication and the reload, record and digests included.
@(private = "file")
Substitution :: struct {
	w:         World,
	home_root: string,
	source:    string,
	done:      bool,
}

@(private = "file")
substitute_action :: proc(data: rawptr, point: Install_Point) {
	x := (^Substitution)(data)
	if point != .Published {return}
	index, indexed := within(x.home_root, INDEX_NAME)
	tree, placed := within(x.home_root, "installed/acting")
	if !indexed || !placed || posix.unlink(cstr(index)) != .OK || !remove_tree(tree) {return}
	result := run_node_install({"acting", "--source", x.source}, x.w.env, context.temp_allocator)
	x.done = result.code == EXIT_OK
}

// A signed action has its whole argument list before its release is fetched,
// and what is installed must declare what was signed.
@(test)
a_signed_action_is_prepared_before_it_is_acquired :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ACTION :: "id = \"acting\"\nname = \"N\"\nversion = \"1.0.0\"\n[[actions]]\nname = \"report\"\nexecutable = \"run.sh\"\nargs = [\"fixed\"]\nworkflow_ids = [\"acting/report\"]\n"
	SCRIPT :: "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$NOKO_PLUGIN_ROOT/words\"\nexit 7\n"
	argv := []string{"action", "acting", "report", "--loud", "--", "tail", "two words", "--offline"}

	// An action buffers standard input, which here is empty.
	terminal := posix.dup(posix.STDIN_FILENO)
	empty := posix.open("/dev/null", {.CLOEXEC})
	if !testing.expect(t, terminal >= 0 && empty >= 0 && posix.dup2(empty, posix.STDIN_FILENO) == posix.STDIN_FILENO) {return}
	posix.close(empty)
	defer {
		posix.dup2(terminal, posix.STDIN_FILENO)
		posix.close(terminal)
	}

	for substituted in ([2]bool{false, true}) {
		w, made := make_world(t)
		if !made {return}
		defer remove_world(w)
		publisher: Publisher
		if !publisher_make(t, &publisher) || !write_config(t, w, &publisher) {return}
		index := signed_manifests(&publisher, {"acting"}, {ACTION}, script = SCRIPT)
		archive := release_archive(ACTION, SCRIPT)
		home_root, rooted := store_root(w.env.home)
		if !testing.expect(t, rooted) {return}
		words := join(home_root, "installed/acting/words")

		if !substituted {
			fail := Fail_At{backing = context.temp_allocator, at = 0}
			faults := Faults{catalog_index = index, catalog_archive = archive, launch_memory = {fail_at_proc, &fail}}
			result := run_plugin(argv, fixture_env(w, &faults), context.temp_allocator)
			testing.expect_value(t, fail.hits, 1)
			testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, ARGUMENTS_LOST), "%s", result.diagnostic)
			testing.expect(t, faults.archive_fetches == 0 && faults.launches == 0)
			testing.expect(t, !exists(join(home_root, INDEX_NAME)) && !exists(join(home_root, "installed/acting")))

			healthy := Faults{catalog_index = index, catalog_archive = archive}
			result = run_plugin(argv, fixture_env(w, &healthy), context.temp_allocator)
			testing.expectf(t, result.code == 7, "%d %s", result.code, result.diagnostic)
			testing.expect(t, healthy.archive_fetches == 1 && healthy.launches == 1)
			said, _, _ := read_file(words, 1 << 10)
			testing.expect_value(t, string(said), "fixed\n--loud\ntail\ntwo words\n--offline\n")

			// Installed, the list is complete before the action is admitted.
			if !testing.expect(t, posix.unlink(cstr(words)) == .OK) {return}
			again := Fail_At{backing = context.temp_allocator, at = 0}
			lost := Faults{refuse_fetch = true, launch_memory = {fail_at_proc, &again}}
			result = run_plugin(argv, fixture_env(w, &lost), context.temp_allocator)
			testing.expect_value(t, again.hits, 1)
			testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, ARGUMENTS_LOST), "%s", result.diagnostic)
			testing.expect(t, lost.launches == 0 && !exists(words))
			continue
		}

		source, placed := within(w.root, "other")
		if !testing.expect(t, placed && private_dir(source)) {return}
		changed, _ := strings.replace(ACTION, `args = ["fixed"]`, `args = ["changed"]`, 1)
		if !testing.expect(t, create_file(join(source, "noko-plugin.toml"), transmute([]u8)changed, 0o600)) {return}
		if !testing.expect(t, create_file(join(source, "run.sh"), transmute([]u8)string(SCRIPT), 0o700)) {return}
		x := Substitution{w = w, home_root = home_root, source = source}
		faults := Faults{catalog_index = index, catalog_archive = archive, at = substitute_action, data = &x}
		result := run_plugin(argv, fixture_env(w, &faults), context.temp_allocator)
		testing.expect(t, x.done)
		testing.expectf(t, result.code == EXIT_FAILURE && strings.contains(result.diagnostic, "differs from signed action"), "%d %s", result.code, result.diagnostic)
		testing.expect(t, faults.launches == 0 && !exists(words))
	}
}

// The decimal process ID, under which an earlier build named its stages.
@(private = "file")
process_name :: proc() -> string {
	digits: [24]u8
	return strings.clone(strconv.write_uint(digits[:], u64(posix.getpid()), 10))
}
