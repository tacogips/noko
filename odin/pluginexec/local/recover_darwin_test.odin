#+test
#+build darwin
package pluginexec_local

import "core:strings"
import "core:sys/posix"
import "core:testing"
import px ".."
import reg "../../pluginregistry"

@(private = "file")
CUT_MANIFEST :: "id = \"demo\"\nname = \"Demo\"\nversion = \"1.0.0\"\n[[commands]]\nname = \"hello\"\nexecutable = \"run.sh\"\nstdin = \"stream\"\n"
@(private = "file")
CUT_PROGRAM :: "#!/bin/sh\nexit 7\n"
@(private = "file")
CUT_SERIAL :: 5

// A private home and project. lifetime: all texts live in the temporary
// allocator of the test.
@(private = "file")
Cut :: struct {
	root, home, work: string, // the last two are store roots
	release:          px.Release,
	files:            [2]Tree_File,
	tree:             string,
}

@(private = "file")
cut_open :: proc(t: ^testing.T, c: ^Cut) -> bool {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template := transmute([]u8)strings.concatenate({base, "/pluginrecover.XXXXXXXX", "\x00"})
	if !testing.expect(t, posix.mkdtemp(raw_data(template)) != nil) {return false}
	root, resolved := canonical(string(template[:len(template) - 1]))
	if !testing.expect(t, resolved) {return false}
	c.root = root
	for name, i in ([2]string{"home", "work"}) {
		folder := join(root, name)
		if !testing.expect(t, private_dir(folder)) {return false}
		store, ok := store_root(folder)
		if !testing.expect(t, ok) {return false}
		if i == 0 {c.home = store} else {c.work = store}
	}
	c.files = {
		{MANIFEST_NAME, false, transmute([]u8)string(CUT_MANIFEST)},
		{"run.sh", true, transmute([]u8)string(CUT_PROGRAM)},
	}
	sum, summed := tree_digest(c.files[:])
	if !testing.expect(t, summed) {return false}
	c.tree = strings.clone(string(sum[:]))
	c.release = {
		registry_id     = "local",
		plugin_id       = "demo",
		version         = "1.0.0",
		target          = "any",
		archive_sha256  = strings.repeat("a", 64),
		manifest_sha256 = hex_of(c.files[0].data),
		archive_url     = "http://127.0.0.1:9/demo.tar",
		manifest        = CUT_MANIFEST,
		catalog_serial  = CUT_SERIAL,
	}
	for &b in c.release.signature_sha256 {b = 'b'}
	return testing.expect(t, create_store(c.home) && create_store(c.work))
}

@(private = "file")
cut_close :: proc(c: ^Cut) {
	if c.root != "" {_ = remove_tree(c.root)}
}

@(private = "file")
cut_session :: proc(faults: ^Faults) -> Session {
	return {env = {fault = faults}, out = strings.builder_make(), diag = strings.builder_make()}
}

@(private = "file")
cut_intent :: proc(c: ^Cut, scope: px.Intent_Scope) -> px.Serial_Intent {
	store := c.home if scope == .User else c.work
	return {
		scope = scope,
		registry_id = c.release.registry_id,
		plugin_id = c.release.plugin_id,
		version = c.release.version,
		target = c.release.target,
		archive_sha256 = c.release.archive_sha256,
		serial = CUT_SERIAL,
		root_path = join(store, "installed", "demo"),
		manifest_sha256 = c.release.manifest_sha256,
		tree_sha256 = c.tree,
	}
}

// The one record of a store as it is spelled in the index.
@(private = "file")
spelled_record :: proc(t: ^testing.T, store: string) -> (string, bool) {
	data, _, status := read_file(join(store, INDEX_NAME), 1 << 20)
	if !testing.expect_value(t, status, Read_Status.Ok) {return "", false}
	text := string(data)
	if !testing.expect(t, strings.has_prefix(text, RECORDS_PREFIX) && strings.has_suffix(text, RECORDS_SUFFIX)) {return "", false}
	return text[len(RECORDS_PREFIX):len(text) - len(RECORDS_SUFFIX)], true
}

// The production install cut before its serial is recorded. It leaves its own
// intent and, for a project, its own receipt, which can be taken away.
@(private = "file")
cut_publish :: proc(t: ^testing.T, c: ^Cut, scope: px.Intent_Scope, receipt := true) -> bool {
	faults := Faults{serial_rename = true}
	s := cut_session(&faults)
	manifest, parsed := px.parse_manifest(CUT_MANIFEST)
	if !testing.expect(t, parsed) {return false}
	defer px.destroy_manifest(&manifest)
	store := c.home if scope == .User else c.work
	code := install(&s, store, c.home, store, c.files[:], &manifest, c.release.archive_url, &c.release)
	said := strings.to_string(s.diag)
	if !testing.expectf(t, code == EXIT_FAILURE && strings.contains(said, "recorded serial is unchanged"), "%d %s", code, said) {return false}
	if !testing.expect(t, pending(c, scope)) {return false}
	if scope != .Project {return true}
	stem, _ := intent_stem(cut_intent(c, scope).root_path)
	path := join(c.home, RECEIPTS_DIR, strings.concatenate({stem, ".json"}))
	if !testing.expect(t, exists(path)) {return false}
	return receipt || testing.expect(t, posix.unlink(cstr(path)) == .OK)
}

// Each reconciliation opens both stores afresh, as a restarted command would.
@(private = "file")
reconciled :: proc(t: ^testing.T, c: ^Cut, want: Serial_Recovery, faults: ^Faults = nil, loc := #caller_location) -> bool {
	none: Faults
	s := cut_session(faults != nil ? faults : &none)
	report, ok := recover_serials(&s, c.home)
	said := strings.to_string(s.diag)
	return testing.expect(t, ok, said, loc = loc) && testing.expectf(t, report == want, "%v, want %v: %s", report, want, said, loc = loc)
}

// The recorded serial of the registry, 0 when the file is absent.
@(private = "file")
recorded_serial :: proc(t: ^testing.T, c: ^Cut, loc := #caller_location) -> u64 {
	serials, ok := read_serials(c.home)
	testing.expect(t, ok, loc = loc)
	return serials["local"]
}

@(private = "file")
pending :: proc(c: ^Cut, scope: px.Intent_Scope) -> bool {
	stem, _ := intent_stem(cut_intent(c, scope).root_path)
	return exists(join(c.home, INTENTS_DIR, strings.concatenate({stem, INTENT_SUFFIX})))
}

@(test)
a_cut_install_is_reconciled_from_what_was_published :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	for scope in ([2]px.Intent_Scope{.User, .Project}) {
		// Nothing pending: nothing is read further and nothing is made.
		untouched: Cut
		defer cut_close(&untouched)
		if !cut_open(t, &untouched) || !reconciled(t, &untouched, {}) {return}
		testing.expect(t, !exists(join(untouched.home, INTENTS_DIR)))

		// Cut after the intent alone, and after the tree without a record.
		for tree_written in ([2]bool{false, true}) {
			c: Cut
			defer cut_close(&c)
			if !cut_open(t, &c) {return}
			s := cut_session(nil)
			if !testing.expect(t, persist_intent(&s, c.home, cut_intent(&c, scope))) {return}
			if tree_written && !testing.expect(t, write_tree(cut_intent(&c, scope).root_path, c.files[:])) {return}
			if !reconciled(t, &c, {abandoned = 1}) {return}
			testing.expect(t, !pending(&c, scope))
			testing.expect_value(t, recorded_serial(t, &c), 0)
		}

		// Cut after the record: the serial is recorded once.
		c: Cut
		defer cut_close(&c)
		if !cut_open(t, &c) || !cut_publish(t, &c, scope) {return}
		testing.expect_value(t, recorded_serial(t, &c), 0)
		if !reconciled(t, &c, {advanced = 1}) {return}
		testing.expect(t, !pending(&c, scope))
		testing.expect_value(t, recorded_serial(t, &c), CUT_SERIAL)
		if !reconciled(t, &c, {}) {return}
		testing.expect_value(t, recorded_serial(t, &c), CUT_SERIAL)
		// A project publication gives the user store no release to trust.
		testing.expect_value(t, exists(join(c.home, "verified-releases", "demo.json")), scope == .User)
	}
}

// What a test does while a reconciliation removes an intent. An empty text
// changes nothing.
@(private = "file")
Interference :: struct {
	t:                   ^testing.T,
	path:                string,
	at_capture, after:   []u8, // put at the intent name before and after it is moved away
	captures, restores:  int,
}

@(private = "file")
interfere :: proc(data: rawptr, point: Install_Point) {
	x := (^Interference)(data)
	#partial switch point {
	case .Before_Capture:
		x.captures += 1
		if x.captures == 1 && x.at_capture != nil {
			testing.expect(x.t, posix.unlink(cstr(x.path)) == .OK && create_file(x.path, x.at_capture, 0o600))
		}
	case .After_Capture:
		x.restores += 1
		if x.restores == 1 && x.after != nil {testing.expect(x.t, create_file(x.path, x.after, 0o600))}
	}
}

// The file holds exactly the intent with this serial.
@(private = "file")
holds_serial :: proc(t: ^testing.T, path: string, serial: u64, loc := #caller_location) {
	data, _, status := read_file(path, px.MAX_INTENT_BYTES)
	if !testing.expect_value(t, status, Read_Status.Ok, loc = loc) {return}
	intent, decoded := px.decode_intent(data)
	testing.expect(t, decoded && intent.serial == serial, loc = loc)
}

@(private = "file")
refuses_another :: proc(t: ^testing.T, c: ^Cut, scope: px.Intent_Scope, loc := #caller_location) {
	s := cut_session(nil)
	next := cut_intent(c, scope)
	next.serial = CUT_SERIAL + 20
	testing.expect(t, !persist_intent(&s, c.home, next), loc = loc)
}

@(private = "file")
Removal_Case :: enum u8 {
	Refused, // the captured file cannot be removed
	Replaced, // another intent holds the name when it is moved
	Occupied, // and a third one takes the name before it can go back
	Cut, // interrupted with the file captured
	Unsynced, // removed, the folder sync failed
}

// Only the judged file is removed, and whatever stays is found again.
@(private = "file")
intent_removal_cases :: proc(t: ^testing.T) -> bool {
	for scope in ([2]px.Intent_Scope{.User, .Project}) {
		for which in Removal_Case {
			c: Cut
			defer cut_close(&c)
			if !cut_open(t, &c) || !cut_publish(t, &c, scope) {return false}
			stem, _ := intent_stem(cut_intent(&c, scope).root_path)
			path := join(c.home, INTENTS_DIR, strings.concatenate({stem, INTENT_SUFFIX}))
			captured := join(c.home, INTENTS_DIR, strings.concatenate({stem, CAPTURE_SUFFIX}))
			second, third := cut_intent(&c, scope), cut_intent(&c, scope)
			second.serial, third.serial = CUT_SERIAL + 2, CUT_SERIAL + 3
			second_text, second_ok := px.encode_intent(second)
			third_text, third_ok := px.encode_intent(third)
			if !testing.expect(t, second_ok && third_ok) {return false}

			x := Interference{t = t, path = path}
			faults := Faults{at = interfere, data = &x}
			want := Serial_Recovery{kept = 1}
			switch which {
			case .Refused:
				faults.disposal = true
			case .Replaced:
				x.at_capture = second_text
			case .Occupied:
				x.at_capture, x.after = second_text, third_text
			case .Cut:
				if !testing.expect(t, posix.rename(cstr(path), cstr(captured)) == 0) {return false}
			case .Unsynced:
				faults.clear_sync = true
				want = {unconfirmed = 1}
			}

			if which != .Cut {
				s := cut_session(&faults)
				report, ok := recover_serials(&s, c.home)
				said := strings.to_string(s.diag)
				testing.expectf(t, ok && report == want, "%v %v: %v: %s", scope, which, report, said)
				testing.expect_value(t, x.captures, 1)
				testing.expect_value(t, recorded_serial(t, &c), CUT_SERIAL)
				switch which {
				case .Refused:
					testing.expect(t, strings.contains(said, captured) && !exists(path))
					holds_serial(t, captured, CUT_SERIAL)
				case .Replaced:
					testing.expect(t, strings.contains(said, path) && !exists(captured))
					holds_serial(t, path, CUT_SERIAL + 2)
				case .Occupied:
					testing.expect(t, strings.contains(said, captured))
					holds_serial(t, captured, CUT_SERIAL + 2)
					holds_serial(t, path, CUT_SERIAL + 3)
				case .Unsynced:
					testing.expect(t, !exists(path) && !exists(captured))
				case .Cut:
				}
			}
			if which != .Unsynced {refuses_another(t, &c, scope)}

			// Each file that stayed is judged on its own after a restart.
			next: Serial_Recovery
			final: u64 = CUT_SERIAL
			switch which {
			case .Refused: next = {settled = 1}
			case .Replaced: next, final = {advanced = 1}, CUT_SERIAL + 2
			case .Occupied: next, final = {advanced = 2}, CUT_SERIAL + 3
			case .Cut: next = {advanced = 1}
			case .Unsynced:
			}
			if !reconciled(t, &c, next) || !reconciled(t, &c, {}) {return false}
			testing.expect(t, !exists(path) && !exists(captured))
			testing.expect_value(t, recorded_serial(t, &c), final)
		}
	}
	return true
}

// Moves a store aside after a reconciliation has verified and locked it.
@(private = "file")
Swap :: struct {
	t:           ^testing.T,
	store:       string,
	armed, done: bool,
}

@(private = "file")
swap_store :: proc(data: rawptr, point: Install_Point) {
	x := (^Swap)(data)
	if point != .Store_Bound || !x.armed || x.done {return}
	x.done = true
	testing.expect(x.t, posix.rename(cstr(x.store), cstr(strings.concatenate({x.store, ".moved"}))) == 0 && private_dir(x.store))
}

@(private = "file")
empty_folder :: proc(t: ^testing.T, path: string, loc := #caller_location) {
	names, listed := entry_names(path)
	testing.expectf(t, listed && len(names) == 0, "%s holds %v", path, names, loc = loc)
}

// A store that is not the directory it was is never read, locked or made.
@(private = "file")
store_binding_cases :: proc(t: ^testing.T) -> bool {
	c: Cut
	defer cut_close(&c)
	if !cut_open(t, &c) || !cut_publish(t, &c, .Project) {return false}
	moved := strings.concatenate({c.work, ".moved"})
	sibling := join(c.root, "sibling")
	if !testing.expect(t, private_dir(sibling)) {return false}

	if !testing.expect(t, posix.rename(cstr(c.work), cstr(moved)) == 0 && posix.symlink(cstr(sibling), cstr(c.work)) == .OK) {return false}
	if !reconciled(t, &c, {kept = 1}) {return false}
	empty_folder(t, sibling)
	if !testing.expect(t, posix.unlink(cstr(c.work)) == .OK && posix.rename(cstr(moved), cstr(c.work)) == 0) {return false}

	lock_file := join(c.work, INDEX_LOCK)
	if !testing.expect(t, posix.unlink(cstr(lock_file)) == .OK) {return false}
	if !reconciled(t, &c, {kept = 1}) {return false}
	testing.expect(t, !exists(lock_file))
	if !testing.expect(t, create_file(lock_file, nil, 0o600)) {return false}

	x := Swap{t = t, store = c.work, armed = true}
	faults := Faults{at = swap_store, data = &x}
	if !reconciled(t, &c, {kept = 1}, &faults) {return false}
	testing.expect(t, x.done)
	empty_folder(t, c.work)
	if !testing.expect(t, posix.rmdir(cstr(c.work)) == .OK && posix.rename(cstr(moved), cstr(c.work)) == 0) {return false}

	testing.expect(t, pending(&c, .Project))
	testing.expect_value(t, recorded_serial(t, &c), 0)
	return reconciled(t, &c, {advanced = 1})
}

// The source bytes are borrowed until the caller finishes with the document.
@(private = "file")
installed_record_document :: proc(t: ^testing.T, original, store, root: string) -> (reg.Document, bool) {
	doc, status := reg.decode(original, store, context.allocator)
	if testing.expect_value(t, status, reg.Status.Ok) &&
	   testing.expect_value(t, len(doc.records), 1) {
		r := &doc.records[0]
		if testing.expect(t, r.id == "demo" && r.enabled && r.source == .Installed && r.root_path == root) {
			return doc, true
		}
	}
	reg.destroy_document(&doc)
	return {}, false
}

@(private = "file")
linked_record :: proc(doc: ^reg.Document, root, uri: string) {
	r := &doc.records[0]
	r.root_path, r.source, r.source_uri = root, .Linked, uri
	r.replaced += {.Root_Path, .Source_Kind, .Source_URI}
}

@(private = "file")
linked_readback :: proc(t: ^testing.T, doc: ^reg.Document, store, root, uri: string) -> bool {
	data, status := reg.encode(doc, context.allocator)
	if !testing.expect_value(t, status, reg.Status.Ok) {return false}
	defer delete(data)
	read, decoded := reg.decode(string(data[:]), store, context.allocator)
	defer reg.destroy_document(&read)
	if !testing.expect_value(t, decoded, reg.Status.Ok) || !testing.expect_value(t, len(read.records), 1) {return false}
	r := &read.records[0]
	return testing.expect(t, r.enabled && r.source == .Linked && r.root_path == root && r.source_uri == uri)
}

@(private = "file")
linked_url_controls :: proc(t: ^testing.T, doc: ^reg.Document, store, root: string) -> bool {
	space := join(root, "space only")
	uri, status := reg.file_uri(space, context.temp_allocator)
	SPACE_SUFFIX :: "/space%20only"
	if !testing.expect(t, status == .Ok && strings.has_suffix(uri, SPACE_SUFFIX)) {return false}
	linked_record(doc, space, uri)
	if !linked_readback(t, doc, store, space, uri) {return false}

	prefix := uri[:len(uri) - len(SPACE_SUFFIX)]
	for bad in ([7][2]string{
		{"a#", "/a#"},
		{"a?", "/a?"},
		{"a%", "/a%"},
		{"a?", "/a%3f"},
		{"a/b", "/a%2Fb"},
		{"a", "/%61"},
		{"a", "/b"},
	}) {
		path := join(root, bad[0])
		spelling, alloc_err := strings.concatenate({prefix, bad[1]}, context.temp_allocator)
		if !testing.expect(t, alloc_err == nil) {return false}
		canonical_uri, canonical_status := reg.file_uri(path, context.temp_allocator)
		if !testing.expect_value(t, canonical_status, reg.Status.Ok) {return false}
		linked_record(doc, path, canonical_uri)
		if !linked_readback(t, doc, store, path, canonical_uri) {return false}
		doc.records[0].source_uri = spelling
		data, encoded := reg.encode(doc, context.allocator)
		if !testing.expect_value(t, encoded, reg.Status.Ok) {return false}
		defer delete(data)
		read, decoded := reg.decode(string(data[:]), store, context.allocator)
		defer reg.destroy_document(&read)
		if !testing.expect_value(t, decoded, reg.Status.Invalid_Document) {return false}
	}
	return true
}

// Nothing is opened through a record that is not an enabled installed one.
@(private = "file")
foreign_record_cases :: proc(t: ^testing.T) -> bool {
	for scope in ([2]px.Intent_Scope{.User, .Project}) {
		c: Cut
		defer cut_close(&c)
		if !cut_open(t, &c) || !cut_publish(t, &c, scope) {return false}
		store := c.home if scope == .User else c.work
		index := join(store, INDEX_NAME)
		original, _, status := read_file(index, 1 << 20, context.temp_allocator)
		if !testing.expect_value(t, status, Read_Status.Ok) {return false}
		original_text := string(original)
		if !testing.expect(t, strings.has_prefix(original_text, RECORDS_PREFIX) && strings.has_suffix(original_text, RECORDS_SUFFIX)) {return false}
		installed := cut_intent(&c, scope).root_path
		linked_doc := installed_record_document(t, original_text, store, installed) or_return
		defer reg.destroy_document(&linked_doc)
		if !linked_url_controls(t, &linked_doc, store, c.root) {return false}

		outside := join(c.root, `out side%#?雪"\back`)
		if !testing.expect(t, write_tree(outside, c.files[:])) {return false}
		uri, uri_status := reg.file_uri(outside, context.temp_allocator)
		if !testing.expect(t, uri_status == .Ok && strings.has_suffix(uri, "/out%20side%25%23%3F%E9%9B%AA%22%5Cback")) {return false}
		linked_record(&linked_doc, outside, uri)
		linked, encoded := reg.encode(&linked_doc, context.allocator)
		if !testing.expect_value(t, encoded, reg.Status.Ok) {return false}
		defer delete(linked)
		read_linked, linked_status := reg.decode(string(linked[:]), store, context.allocator)
		defer reg.destroy_document(&read_linked)
		if !testing.expect_value(t, linked_status, reg.Status.Ok) || !testing.expect_value(t, len(read_linked.records), 1) {return false}
		r := &read_linked.records[0]
		if !testing.expect(t, r.enabled && r.source == .Linked && r.root_path == outside && r.source_uri == uri) {return false}

		disabled_doc := installed_record_document(t, original_text, store, installed) or_return
		defer reg.destroy_document(&disabled_doc)
		disabled_doc.records[0].enabled = false
		disabled_doc.records[0].replaced += {.Enabled}
		disabled, disabled_encoded := reg.encode(&disabled_doc, context.allocator)
		if !testing.expect_value(t, disabled_encoded, reg.Status.Ok) {return false}
		defer delete(disabled)
		read_disabled, disabled_status := reg.decode(string(disabled[:]), store, context.allocator)
		defer reg.destroy_document(&read_disabled)
		if !testing.expect_value(t, disabled_status, reg.Status.Ok) || !testing.expect_value(t, len(read_disabled.records), 1) {return false}
		d := &read_disabled.records[0]
		if !testing.expect(t, d.id == "demo" && !d.enabled && d.source == .Installed && d.root_path == installed) {return false}

		faults: Faults
		for text, i in ([3][]u8{linked[:], disabled[:], original}) {
			if !testing.expect(t, posix.unlink(cstr(index)) == .OK && create_file(index, text, 0o600)) {return false}
			healthy := i == 2
			want := Serial_Recovery{advanced = 1} if healthy else Serial_Recovery{kept = 1}
			if !reconciled(t, &c, want, &faults) {return false}
			testing.expect_value(t, faults.recover_reads, 1 if healthy else 0)
			testing.expect_value(t, pending(&c, scope), !healthy)
			testing.expect_value(t, recorded_serial(t, &c), CUT_SERIAL if healthy else 0)
		}
	}
	return true
}

@(test)
recovery_keeps_what_it_cannot_confirm :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	if !intent_removal_cases(t) || !store_binding_cases(t) || !foreign_record_cases(t) {return}

	// A project publication without a receipt has no release.
	bare: Cut
	defer cut_close(&bare)
	if !cut_open(t, &bare) || !cut_publish(t, &bare, .Project, false) {return}
	if !reconciled(t, &bare, {kept = 1}) {return}
	testing.expect(t, pending(&bare, .Project))
	testing.expect_value(t, recorded_serial(t, &bare), 0)

	for scope in ([2]px.Intent_Scope{.User, .Project}) {
		// Installed bytes replaced after the publication.
		swapped: Cut
		defer cut_close(&swapped)
		if !cut_open(t, &swapped) || !cut_publish(t, &swapped, scope) {return}
		program := join(cut_intent(&swapped, scope).root_path, "run.sh")
		if !testing.expect(t, posix.unlink(cstr(program)) == .OK && create_file(program, transmute([]u8)string("#!/bin/sh\nexit 0\n"), 0o700)) {return}
		if !reconciled(t, &swapped, {kept = 1}) {return}
		testing.expect(t, pending(&swapped, scope))
		testing.expect_value(t, recorded_serial(t, &swapped), 0)

		// The same bytes published as another release.
		other: Cut
		defer cut_close(&other)
		if !cut_open(t, &other) || !cut_publish(t, &other, scope) {return}
		store := other.home if scope == .User else other.work
		spelled, found := spelled_record(t, store)
		if !found {return}
		changed := other.release
		changed.version = "1.0.1"
		s := cut_session(nil)
		if scope == .User {
			made: Object_Id
			if !testing.expect(t, write_verified(store, &changed, other.tree, spelled, &made, &s)) {return}
		} else if !testing.expect(t, write_receipt(&s, other.home, store, cut_intent(&other, scope).root_path, &changed, other.tree, spelled)) {
			return
		}
		if !reconciled(t, &other, {kept = 1}) {return}
		testing.expect(t, pending(&other, scope))
		testing.expect_value(t, recorded_serial(t, &other), 0)

		// A store that cannot be synced confirms nothing; a later run does.
		unsynced: Cut
		defer cut_close(&unsynced)
		if !cut_open(t, &unsynced) || !cut_publish(t, &unsynced, scope) {return}
		unconfirmed := Faults{recover_sync = true}
		if !reconciled(t, &unsynced, {kept = 1}, &unconfirmed) {return}
		testing.expect_value(t, recorded_serial(t, &unsynced), 0)
		// The serial is renamed and its folder not synced: the intent stays.
		half := Faults{serial_sync = true}
		if !reconciled(t, &unsynced, {kept = 1}, &half) {return}
		testing.expect(t, pending(&unsynced, scope))
		if !reconciled(t, &unsynced, {settled = 1}) {return}
		testing.expect(t, !pending(&unsynced, scope))
		testing.expect_value(t, recorded_serial(t, &unsynced), CUT_SERIAL)

		// A newer serial is never lowered.
		newer: Cut
		defer cut_close(&newer)
		if !cut_open(t, &newer) || !cut_publish(t, &newer, scope) {return}
		if !testing.expect(t, create_file(join(newer.home, SERIALS_NAME), transmute([]u8)string(`{"local":9,"other":2}`), 0o600)) {return}
		if !reconciled(t, &newer, {settled = 1}) {return}
		testing.expect_value(t, recorded_serial(t, &newer), 9)
	}

	// A pending intent is not replaced, a failed stage leaves none and a damaged
	// one stays where it is.
	c: Cut
	defer cut_close(&c)
	if !cut_open(t, &c) {return}
	failing := Faults{intent_stage = .Sync}
	refused := cut_session(&failing)
	testing.expect(t, !persist_intent(&refused, c.home, cut_intent(&c, .User)))
	testing.expect(t, !pending(&c, .User))
	if !reconciled(t, &c, {}) {return}
	s := cut_session(nil)
	first := cut_intent(&c, .User)
	if !testing.expect(t, persist_intent(&s, c.home, first)) {return}
	second := first
	second.serial = CUT_SERIAL + 1
	testing.expect(t, !persist_intent(&s, c.home, second))
	stem, _ := intent_stem(first.root_path)
	path := join(c.home, INTENTS_DIR, strings.concatenate({stem, INTENT_SUFFIX}))
	data, _, status := read_file(path, px.MAX_INTENT_BYTES)
	testing.expect_value(t, status, Read_Status.Ok)
	kept, decoded := px.decode_intent(data)
	testing.expect(t, decoded && kept.serial == CUT_SERIAL)
	if !testing.expect(t, posix.unlink(cstr(path)) == .OK && create_file(path, data[:len(data) - 1], 0o600)) {return}
	if !reconciled(t, &c, {kept = 1}) {return}
	testing.expect(t, exists(path))
}

// One record is held at a time: the scratch peak follows the largest tree and
// not the number of intents.
@(test)
a_reconciliation_holds_one_record_at_a_time :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	TREE :: 1024 * 1024
	c: Cut
	defer cut_close(&c)
	if !cut_open(t, &c) {return}
	program := make([]u8, TREE)
	for &b in program {b = '#'}
	copy(program, CUT_PROGRAM)
	c.files[1].data = program
	sum, summed := tree_digest(c.files[:])
	if !testing.expect(t, summed) {return}
	c.tree = strings.clone(string(sum[:]))

	// Three equal trees: two projects and the user store. The projects are
	// published while the user index is empty, which the user's duplicate check
	// would otherwise refuse, and each cut is reconciled before the next: its
	// serial is recorded once and the later ones are covered.
	first_project := c.work
	second := join(c.root, "second")
	if !testing.expect(t, private_dir(second)) {return}
	second_project, rooted := store_root(second)
	if !testing.expect(t, rooted && create_store(second_project)) {return}
	Place :: struct {store: string, scope: px.Intent_Scope}
	places := [3]Place{{first_project, .Project}, {second_project, .Project}, {c.home, .User}}
	for place, i in places {
		c.work = place.store if place.scope == .Project else first_project
		if !cut_publish(t, &c, place.scope) {return}
		if place.scope == .User && !testing.expect(t, exists(join(c.home, "verified-releases", "demo.json"))) {return}
		if !reconciled(t, &c, {advanced = 1} if i == 0 else {settled = 1}) {return}
		if !testing.expect(t, !pending(&c, place.scope)) {return}
		if !testing.expect_value(t, recorded_serial(t, &c), CUT_SERIAL) {return}
	}
	for place in places {
		c.work = place.store if place.scope == .Project else first_project
		s := cut_session(nil)
		if !testing.expect(t, persist_intent(&s, c.home, cut_intent(&c, place.scope))) {return}
	}
	// The last one has lost its receipt and stays.
	c.work = second_project
	stem, _ := intent_stem(cut_intent(&c, .Project).root_path)
	receipt := join(c.home, RECEIPTS_DIR, strings.concatenate({stem, ".json"}))
	if !testing.expect(t, posix.unlink(cstr(receipt)) == .OK) {return}
	retained := join(c.home, INTENTS_DIR, strings.concatenate({stem, INTENT_SUFFIX}))

	faults: Faults
	s := cut_session(&faults)
	report, ok := recover_serials(&s, c.home)
	said := strings.to_string(s.diag)
	testing.expectf(t, ok && report == {settled = 2, kept = 1}, "%v: %s", report, said)
	testing.expect_value(t, faults.recover_reads, 3)
	testing.expectf(t, faults.recover_peak > TREE && faults.recover_peak < 2 * TREE, "peak %d", faults.recover_peak)
	// The diagnostic outlives the record it was made from.
	testing.expect(t, strings.contains(said, retained), said)
	testing.expect_value(t, recorded_serial(t, &c), CUT_SERIAL)
}
