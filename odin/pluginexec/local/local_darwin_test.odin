#+test
#+build darwin
package pluginexec_local

import "core:strings"
import "core:sys/posix"
import "core:testing"
import px ".."
import reg "../../pluginregistry"

@(private = "file")
World :: struct {
	root: string,
	env:  Env,
}

@(private = "file")
MANIFEST :: "id = \"demo\"\nname = \"Demo\"\nversion = \"1.0.0\"\n[[commands]]\nname = \"hello\"\nexecutable = \"run.sh\"\nstdin = \"stream\"\n"

@(private = "file")
make_world :: proc(t: ^testing.T) -> World {
	context.allocator = context.temp_allocator
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template := make([]u8, 1024)
	copy(template, strings.concatenate({base, "/pluginexec.XXXXXXXX"}))
	testing.expect(t, posix.mkdtemp(raw_data(template)) != nil)
	root, ok := canonical(string(cstring(raw_data(template))))
	testing.expect(t, ok)
	for dir in ([]string{"home", "work", "source"}) {
		testing.expect(t, private_dir(join(root, dir)))
	}
	testing.expect(t, create_file(join(root, "source/noko-plugin.toml"), transmute([]u8)string(MANIFEST), 0o600))
	script := "#!/bin/sh\nexit 7\n"
	testing.expect(t, create_file(join(root, "source/run.sh"), transmute([]u8)script, 0o700))
	return {root, {home = join(root, "home"), cwd = join(root, "work"), executable = "/usr/bin/true"}}
}

@(private = "file")
remove_world :: proc(w: World) {
	context.allocator = context.temp_allocator
	_ = remove_tree(w.root)
}

@(private = "file")
expect :: proc(t: ^testing.T, result: Result, code: int, text: string) {
	r := result
	defer destroy_result(&r)
	testing.expect_value(t, r.code, code)
	testing.expect(t, strings.contains(r.out, text) || strings.contains(r.diagnostic, text), r.diagnostic)
}

@(private = "file")
installed :: proc(t: ^testing.T, w: World) {
	source := strings.concatenate({w.root, "/source"}, context.temp_allocator)
	expect(t, run_node_install({"demo", "--source", source}, w.env), EXIT_OK, "")
}

@(test)
install_lists_launches_and_refuses_duplicates :: proc(t: ^testing.T) {
	w := make_world(t)
	defer remove_world(w)
	installed(t, w)
	expect(t, run_plugin({"exec", "--list"}, w.env), EXIT_OK, "hello\n")
	expect(t, run_plugin({"exec", "hello"}, w.env), 7, "")
	source := strings.concatenate({w.root, "/source"}, context.temp_allocator)
	expect(t, run_node_install({"demo", "--source", source}, w.env), EXIT_FAILURE, "already installed")
	expect(t, run_plugin({"exec", "absent"}, w.env), EXIT_USAGE, "plugin command not found")
}

@(test)
drifted_executable_is_refused_before_launch :: proc(t: ^testing.T) {
	w := make_world(t)
	defer remove_world(w)
	installed(t, w)
	context.allocator = context.temp_allocator
	path := join(w.env.home, ".noko/plugins/installed/demo/run.sh")
	testing.expect(t, posix.unlink(cstr(path)) == .OK)
	changed := "#!/bin/sh\nexit 0\n"
	testing.expect(t, create_file(path, transmute([]u8)changed, 0o700))
	expect(t, run_plugin({"exec", "hello"}, w.env, context.temp_allocator), EXIT_FAILURE, "executable changed")
}

@(test)
project_catalog_and_unconfigured_download_refuse :: proc(t: ^testing.T) {
	w := make_world(t)
	defer remove_world(w)
	expect(t, run_plugin({"download", "demo"}, w.env), EXIT_FAILURE, "endpoint is not configured")
	context.allocator = context.temp_allocator
	testing.expect(t, private_dir(join(w.env.cwd, ".noko")))
	config := "[plugin.catalog]\nregistry_id = \"local\"\n"
	testing.expect(t, create_file(join(w.env.cwd, ".noko/config.toml"), transmute([]u8)config, 0o600))
	expect(t, run_plugin({"download", "demo"}, w.env, context.temp_allocator), EXIT_FAILURE, "user-only")
}

@(private = "file")
installed_again :: proc(t: ^testing.T, w: World, directory, id, scope: string) {
	source := strings.concatenate({w.root, "/", directory}, context.temp_allocator)
	testing.expect(t, private_dir(source))
	manifest, _ := strings.replace(MANIFEST, `id = "demo"`, strings.concatenate({`id = "`, id, `"`}, context.temp_allocator), 1, context.temp_allocator)
	testing.expect(t, create_file(join(source, "noko-plugin.toml"), transmute([]u8)manifest, 0o600))
	testing.expect(t, create_file(join(source, "run.sh"), transmute([]u8)string("#!/bin/sh\nexit 7\n"), 0o700))
	expect(t, run_node_install({id, "--source", source, "--scope", scope}, w.env, context.temp_allocator), EXIT_OK, "")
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
	w := make_world(t)
	defer remove_world(w)
	installed_again(t, w, "peer", "other", "user")
	home_root, rooted := store_root(w.env.home)
	testing.expect(t, rooted)
	index := join(home_root, INDEX_NAME)
	before, _, _ := read_file(index, 1 << 20)
	files, readable := read_tree(join(w.root, "source"))
	testing.expect(t, readable)
	manifest, valid := px.parse_manifest(MANIFEST)
	testing.expect(t, valid)
	defer px.destroy_manifest(&manifest)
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
	env := w.env
	env.fault = &faults
	session := Session{env = env}
	session.out = strings.builder_make()
	session.diag = strings.builder_make()
	code := install(&session, home_root, home_root, files, &manifest, "https://catalog.example.test/demo.zip", &release)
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
	before:    int,
	after:     int,
	owned:     [2]Object_Id, // the install's sidecar and tree as they were captured
	planted:   Object_Id, // what replaced one of them
	later:     Object_Id, // what took the public name after the capture
}

@(private = "file")
holder_of :: proc(home_root: string) -> string {
	names, _ := entry_names(home_root)
	for name in names {
		if strings.has_prefix(name, ".discard.") {return join(home_root, name)}
	}
	return ""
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
		case .Holder_Not_Empty:
			if at == 0 {_ = create_file(join(holder_of(r.home_root), "kept"), transmute([]u8)string(SENTINEL), 0o600)}
		case .Object_Lost:
			if at == 0 {_ = posix.rename(cstr(join(holder_of(r.home_root), "object")), cstr(join(r.home_root, "moved-away")))}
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
	w := make_world(t)
	defer remove_world(w)
	installed_again(t, w, "peer", "other", "user")
	home_root, rooted := store_root(w.env.home)
	testing.expect(t, rooted)
	files, readable := read_tree(join(w.root, "source"))
	testing.expect(t, readable)
	manifest, valid := px.parse_manifest(MANIFEST)
	testing.expect(t, valid)
	defer px.destroy_manifest(&manifest)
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
	env := w.env
	env.fault = &faults
	session := Session{env = env}
	session.out = strings.builder_make()
	session.diag = strings.builder_make()
	code := install(&session, home_root, home_root, files, &manifest, "https://catalog.example.test/demo.zip", &release)
	testing.expect_value(t, code, EXIT_FAILURE)
	diagnostic := strings.to_string(session.diag)
	testing.expect_value(t, rival.before, 2)
	testing.expect_value(t, rival.after, 2)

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
		testing.expect_value(t, left[0], holder_of(home_root))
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
		w := make_world(t)
		defer remove_world(w)
		installed_again(t, w, "peer", "other", "user")
		home_root, rooted := store_root(w.env.home)
		testing.expect(t, rooted)
		index := join(home_root, INDEX_NAME)
		before, _, _ := read_file(index, 1 << 20)
		files, readable := read_tree(join(w.root, "source"))
		testing.expect(t, readable)
		manifest, valid := px.parse_manifest(MANIFEST)
		testing.expect(t, valid)
		defer px.destroy_manifest(&manifest)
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
		env := w.env
		env.fault = &faults
		session := Session{env = env}
		session.out = strings.builder_make()
		session.diag = strings.builder_make()
		code := install(&session, home_root, home_root, files, &manifest, "https://catalog.example.test/demo.zip", &release)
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
			testing.expect_value(t, verified.tree_digest, tree_digest(files))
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
	w := make_world(t)
	defer remove_world(w)
	// A catalog is configured, so an absent command would be fetched.
	testing.expect(t, private_dir(join(w.env.home, ".config")) && private_dir(join(w.env.home, ".config/noko")))
	config := strings.concatenate({"[plugin.catalog]\nurl = \"http://127.0.0.1:9/index.json\"\nregistry_id = \"local\"\nkeys = [\"ed25519:", strings.repeat("0", 64), "\"]\n"})
	testing.expect(t, create_file(join(w.env.home, ".config/noko/config.toml"), transmute([]u8)config, 0o600))
	run :: proc(w: World, argv: []string, collect_at: int) -> (Result, Faults) {
		// No request leaves the machine.
		faults := Faults{collect_at = collect_at, refuse_fetch = true}
		env := w.env
		env.fault = &faults
		result := run_plugin(argv, env, context.temp_allocator)
		return result, faults
	}
	absent, seen := run(w, {"exec", "hello"}, 0)
	testing.expect(t, absent.code != EXIT_OK && seen.fetches == 1 && seen.launches == 0, absent.diagnostic)
	_, lost := run(w, {"exec", "hello"}, 1)
	testing.expect(t, lost.fetches == 0 && lost.launches == 0)

	installed(t, w)
	one, single := run(w, {"exec", "hello"}, 0)
	testing.expect(t, one.code == 7 && single.fetches == 0 && single.launches == 1, one.diagnostic)

	installed_again(t, w, "project-source", "demo", "project")
	two, ambiguous := run(w, {"exec", "hello"}, 0)
	testing.expect(t, two.code == EXIT_FAILURE && ambiguous.fetches == 0 && ambiguous.launches == 0)
	testing.expect(t, strings.contains(two.diagnostic, px.launch_refusal_text(.Ambiguous)), two.diagnostic)
	// Two stores, then two matches: each collection fails in turn.
	for at in 1 ..= 4 {
		result, faults := run(w, {"exec", "hello"}, at)
		testing.expect_value(t, faults.collected, at)
		testing.expect(t, result.code == EXIT_FAILURE && faults.fetches == 0 && faults.launches == 0)
		testing.expectf(t, strings.contains(result.diagnostic, "plugin lookup is incomplete"), "%d: %s", at, result.diagnostic)
	}
}
