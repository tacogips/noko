#+build darwin
// Installed evidence: lock selection, admission receipts and the tree join.
package pkgcli

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import view "../pkgview"

@(private)
LOCK_NAMES := [2]string{"noko-lock.json", "riela-lock.json"}

@(private)
LOCK_FIELDS := []string{"lockfileVersion", "generatedBy", "packages"}
@(private)
ENTRY_FIELDS := []string{"name", "version", "kind", "registry", "branch", "integrity", "checksum", "checksumAlgorithm", "source", "dependencies", "plugins", "addons"}
@(private)
SOURCE_FIELDS := []string{"kind", "reference", "gitRevision", "archiveDigestAlgorithm", "archiveDigest"}
@(private)
LOCK_PLUGIN_FIELDS := []string{"name", "version", "sourcePath", "executionKind", "contentDigest"}

@(private)
Locked :: struct {
	name:         string,
	entry:        Value, // canonical typed entry in authored array order
	fingerprint:  [32]u8,
	dependencies: []string,
}

// Keep known keys only. A null optional member counts as absent. A refused
// append refuses the object: get indexes items by the position of a key.
@(private)
pick :: proc(v: Value, fields: []string) -> (Value, bool) {
	if v.kind != .Object {return {}, false}
	keys := make([dynamic]string)
	items := make([dynamic]Value)
	for k, i in v.keys {
		if !slice.contains(fields, k) {return {}, false}
		if v.items[i].kind == .Null {continue}
		if _, failed := append(&keys, k); failed != nil {return {}, false}
		if _, failed := append(&items, v.items[i]); failed != nil {return {}, false}
	}
	return Value{kind = .Object, keys = keys[:], items = items[:]}, true
}

@(private)
strings_only :: proc(v: Value, except: []string) -> bool {
	for k, i in v.keys {
		if !slice.contains(except, k) && v.items[i].kind != .String {return false}
	}
	return true
}

// v with key set to value, moved to the end.
@(private)
replace :: proc(v: Value, key: string, value: Value) -> (Value, bool) {
	keys, keys_failed := make([]string, len(v.keys) + 1)
	items, items_failed := make([]Value, len(v.keys) + 1)
	if keys_failed != nil || items_failed != nil {return {}, false}
	count := 0
	for k, i in v.keys {
		if k == key {continue}
		keys[count], items[count] = k, v.items[i]
		count += 1
	}
	keys[count], items[count] = key, value
	return Value{kind = .Object, keys = keys[:count + 1], items = items[:count + 1]}, true
}

@(private)
drop_member :: proc(v: Value, key: string) -> (Value, bool) {
	keys, keys_failed := make([]string, len(v.keys))
	items, items_failed := make([]Value, len(v.keys))
	if keys_failed != nil || items_failed != nil {return {}, false}
	count := 0
	for k, i in v.keys {
		if k == key {continue}
		keys[count], items[count] = k, v.items[i]
		count += 1
	}
	return Value{kind = .Object, keys = keys[:count], items = items[:count]}, true
}

@(private)
compare_values :: proc(a, b: Value) -> bool {
	for key in ([]string{"name", "version", "sourcePath", "executionKind", "contentDigest"}) {
		x, xok := get(a, key)
		y, yok := get(b, key)
		if xok != yok {return yok}
		if x.s != y.s {return x.s < y.s}
	}
	return false
}

@(private)
lock_entry :: proc(key: string, raw: Value) -> (l: Locked, ok: bool) {
	v := pick(raw, ENTRY_FIELDS) or_return
	name := text_of(v, "name")
	if name != key || !view.valid_package_name(name) || !strings_only(v, {"integrity", "source", "dependencies", "plugins", "addons"}) {return}
	kind := text_of(v, "kind")
	if kind == "node-addon" {v = replace(v, "kind", str("plugin")) or_return} else if kind != "workflow" && kind != "plugin" {return}

	source_raw := get(v, "source") or_return
	source := pick(source_raw, SOURCE_FIELDS) or_return
	if !strings_only(source, {}) {return}
	switch text_of(source, "kind") {
	case "Source", "Archive", "Installed", "Registry", "GitHub":
	case: return
	}
	v = replace(v, "source", source) or_return

	if integrity, has := get(v, "integrity"); has {
		n := normalize(integrity, .Integrity) or_return
		_ = get(n, "digest") or_return
		defaulted := with_default(n, "algorithm", str("sha256")) or_return
		v = replace(v, "integrity", defaulted) or_return
	}

	dependencies, has_dependencies := get(v, "dependencies")
	if !has_dependencies {dependencies = Value{kind = .Array}}
	if dependencies.kind != .Array {return}
	names := make([dynamic]string)
	for d in dependencies.items {
		if d.kind != .String {return}
		if _, failed := append(&names, d.s); failed != nil {return}
	}
	slice.sort(names[:])
	v = replace(v, "dependencies", dependencies) or_return

	plugins, has_plugins := get(v, "plugins")
	legacy, has_legacy := get(v, "addons")
	if has_plugins && has_legacy {return}
	if has_legacy {plugins = legacy}
	if !has_plugins && !has_legacy {plugins = Value{kind = .Array}}
	if plugins.kind != .Array {return}
	items, items_failed := make([]Value, len(plugins.items))
	if items_failed != nil {return}
	for p, i in plugins.items {
		n := pick(p, LOCK_PLUGIN_FIELDS) or_return
		if !strings_only(n, {}) || text_of(n, "name") == "" || text_of(n, "version") == "" {return}
		items[i] = n
	}
	if has_legacy {v = drop_member(v, "addons") or_return}
	v = replace(v, "plugins", Value{kind = .Array, items = items}) or_return

	// The fingerprint covers the typed entry with sorted dependencies and plugins.
	sorted_names, sorted_failed := make([]Value, len(names))
	if sorted_failed != nil {return}
	for n, i in names {sorted_names[i] = str(n)}
	sorted_plugins, clone_failed := slice.clone(items)
	if clone_failed != nil {return}
	slice.sort_by(sorted_plugins, compare_values)
	canonical := replace(v, "dependencies", Value{kind = .Array, items = sorted_names}) or_return
	canonical = replace(canonical, "plugins", Value{kind = .Array, items = sorted_plugins}) or_return
	text := encode_json(canonical)
	return Locked{name, v, view.sha256_raw(transmute([]u8)text), names[:]}, true
}

@(private)
Lock :: struct {
	file:    string,
	bytes:   []u8,
	entries: []Locked,
}

@(private)
read_lock :: proc(root: i32) -> (l: Lock, err: string) {
	for name in LOCK_NAMES {
		data, _, result := read_at(root, name, MANIFEST_LIMIT)
		if result == .Absent {continue}
		if result != .Found {return l, "unreadable lockfile"}
		raw, ok := parse_json(data)
		if !ok {return l, "malformed lockfile"}
		v, shaped := pick(raw, LOCK_FIELDS)
		version, has_version := get(v, "lockfileVersion")
		generated, has_generated := get(v, "generatedBy")
		packages, has_packages := get(v, "packages")
		if !shaped || !has_version || version.kind != .Int || version.s != "1" || !has_generated || generated.kind != .String || !has_packages || packages.kind != .Object {
			return l, "unsupported lockfile"
		}
		entries := make([dynamic]Locked)
		for key, i in packages.keys {
			entry, good := lock_entry(key, packages.items[i])
			if !good {return l, "unsupported lockfile entry"}
			if _, failed := append(&entries, entry); failed != nil {return l, "out of memory"}
		}
		slice.sort_by(entries[:], proc(a, b: Locked) -> bool {return a.name < b.name})
		return Lock{name, data, entries[:]}, ""
	}
	return l, ""
}

@(private)
private_owned :: proc(m: Meta) -> bool {
	return m.uid == u32(posix.geteuid()) && m.mode & 0o077 == 0
}

@(private)
digest_array :: proc(digest: [32]u8) -> Value {
	items, failed := make([]Value, 32)
	if failed != nil {return {}}
	for b, i in digest {items[i] = Value{kind = .Int, s = fmt.aprintf("%d", b)}}
	return Value{kind = .Array, items = items}
}

@(private)
Receipt :: struct {
	bytes:  []u8,
	record: Value,
}

@(private)
RECORD_FIELDS := []string{"storeRoot", "lockRoot", "installation", "name", "version", "kind", "packageDigest", "lockEntryDigest", "workflows", "plugin"}

// Canonical compact sorted envelope with a digest over the canonical record.
@(private)
read_receipt :: proc(store: i32, key: string) -> (r: Receipt, err: string) {
	absent := "incomplete installation evidence: admission receipt"
	info, found := stat_at(store, ".pkg-admissions")
	if found != .Found {return r, absent}
	if !is_dir(info) || !private_owned(info) {return r, "untrusted admission receipt"}
	dir := open_dir_at(store, ".pkg-admissions")
	if dir < 0 {return r, "untrusted admission receipt"}
	defer close_fd(dir)
	file := strings.concatenate({key, ".json"})
	names, listed := list_dir(dir)
	if !listed || !slice.contains(names, file) {return r, absent}
	data, m, result := read_at(dir, file, MANIFEST_LIMIT)
	if result != .Found || !private_owned(m) || m.links != 1 {return r, "untrusted admission receipt"}
	v, ok := parse_json(data)
	if !ok || v.kind != .Object || len(v.keys) != 3 {return r, "malformed admission receipt"}
	schema, has_schema := get(v, "schemaVersion")
	digest, has_digest := get(v, "digest")
	record, has_record := get(v, "record")
	if !has_schema || !has_digest || !has_record || schema.s != "1" || schema.kind != .Int {return r, "unsupported admission receipt"}
	body := encode_json(record)
	if encode_json(digest) != encode_json(digest_array(view.sha256_raw(transmute([]u8)body))) || encode_json(v) != string(data) {
		return r, "malformed admission receipt"
	}
	if record.kind != .Object {return r, "malformed admission receipt"}
	for k in record.keys {
		if !slice.contains(RECORD_FIELDS, k) {return r, "unsupported admission receipt"}
	}
	return Receipt{data, record}, ""
}

// The definitions of one verified installation, as framed for its digest.
@(private)
Captured_Package :: struct {
	name, version: string,
	definitions:   []Definition,
}

@(private)
Scope_Capture :: struct {
	rows:     []view.Row,
	lock:     Lock, // the lockfile the rows were admitted under
	packages: []Captured_Package, // one per lock entry, in its order
	states:   []view.State, // typed readiness, never rendered
	present:  bool, // the package store exists
	evidence: string, // everything that must be unchanged before emission
}

@(private)
ref_less :: proc(a, b: view.Workflow_Ref) -> bool {return a.id < b.id}

// One slot per lock entry in each array, so that none can be shorter than
// another when it is indexed.
@(private = "file")
scope_arrays :: proc(count: int) -> (rows: []view.Row, installed: []view.Installed_Row, shapes: [][2]int, ok: bool) {
	rows_failed, installed_failed, shapes_failed: runtime.Allocator_Error
	rows, rows_failed = make([]view.Row, count)
	installed, installed_failed = make([]view.Installed_Row, count)
	shapes, shapes_failed = make([][2]int, count) // definitions and required loop issues
	return rows, installed, shapes, rows_failed == nil && installed_failed == nil && shapes_failed == nil
}

// Capture and admit every installed row of one scope.
@(private)
capture_scope :: proc(lock_root, store_root: string, held_guard: i32 = -1) -> (s: Scope_Capture, err: string) {
	stamp := strings.builder_make()
	lock_fd, lock_found := open_dir(lock_root)
	if lock_found == .Absent {return s, ""}
	if lock_found != .Found {return s, "unsafe lock root"}
	defer close_fd(lock_fd)
	store, store_found := open_dir(store_root)
	if store_found == .Failed {return s, "unsafe package store"}
	if store_found == .Absent {
		lock, problem := read_lock(lock_fd)
		if problem != "" {return s, problem}
		if len(lock.entries) > 0 {return s, "incomplete installation evidence: package store"}
		return s, ""
	}
	defer close_fd(store)
	s.present = true

	// A borrowed exclusive descriptor is the same open file description as
	// the launch guard, so no second shared lock competes with it.
	guard := held_guard
	if held_guard < 0 {
		guard = i32(posix.openat(posix.FD(store), ".packages.lock", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if guard < 0 && c_errno()^ != ENOENT {return s, "unsafe package store guard"}
	}
	defer if held_guard < 0 {close_fd(guard)}
	guard_missing := guard < 0
	if held_guard >= 0 {
		path, present := stat_at(store, ".packages.lock")
		fd, bound := fd_meta(held_guard)
		if present != .Found || !bound || !is_reg(fd) || !private_owned(fd) || fd.links != 1 ||
		   path.dev != fd.dev || path.ino != fd.ino {return s, "unsafe package store guard"}
		if c_flock(held_guard, 2 | 4) != 0 {return s, "package store is busy"}
	} else if !guard_missing && c_flock(guard, 1 | 4) != 0 {
		return s, "package store is busy"
	}

	if _, journal := stat_at(store, ".pkg-txn.json"); journal != .Absent {return s, "package store has an interrupted transaction"}
	lock, lock_problem := read_lock(lock_fd)
	if lock_problem != "" {return s, lock_problem}
	if len(lock.entries) > 0 && guard_missing {return s, "incomplete installation evidence: store guard"}
	lock_identity, _ := fd_meta(lock_fd)
	store_identity, _ := fd_meta(store)
	fmt.sbprintf(&stamp, "%d %d %s %s %q\n", lock_identity.ino, store_identity.ino, lock.file, string(lock.bytes), store_root)

	rows, installed, shapes, held := scope_arrays(len(lock.entries))
	captured, captured_failed := make([]Captured_Package, len(lock.entries))
	if !held || captured_failed != nil {return s, "out of memory"}
	for entry, at in lock.entries {
		key := view.installed_key(entry.name)
		installation := join(store_root, key)
		names, listed := list_dir(store)
		if !listed || !slice.contains(names, key) {return s, "incomplete installation evidence: installation"}
		tree, tree_found := open_dir(installation)
		if tree_found != .Found {return s, "unsafe installation"}
		p, problem := inspect(tree)
		close_fd(tree)
		if problem != "" {return s, problem}
		if p.digest != p.manifest.digest {return s, "package digest mismatch"}
		receipt, receipt_problem := read_receipt(store, key)
		if receipt_problem != "" {return s, receipt_problem}
		record := receipt.record

		kind := text_of(entry.entry, "kind")
		if kind != "workflow" {return s, "unsupported package kind in lockfile"}
		if plugin, has := get(record, "plugin"); !has || plugin.kind != .Null {return s, "unsupported plugin evidence"}
		integrity, pinned := get(entry.entry, "integrity")
		pin := text_of(integrity, "digest")
		if !pinned || text_of(integrity, "algorithm") != "sha256" || text_of(integrity, "format") != "noko-pkg-sha256-v1" || !view.valid_sha256(pin) {
			return s, "unsupported lock pin"
		}
		if strings.trim_space(text_of(record, "version")) == "" {return s, "stale installation evidence: version"}

		claimed_refs := make([dynamic]view.Workflow_Ref)
		listed_refs, has_refs := get(record, "workflows")
		if !has_refs || listed_refs.kind != .Array {return s, "malformed admission receipt"}
		for x in listed_refs.items {
			if x.kind != .Object || len(x.keys) != 2 {return s, "malformed admission receipt"}
			if _, failed := append(&claimed_refs, view.Workflow_Ref{text_of(x, "id"), text_of(x, "relativePath")}); failed != nil {
				return s, "out of memory"
			}
		}
		slice.sort_by(claimed_refs[:], ref_less)
		observed_refs, refs_failed := make([]view.Workflow_Ref, len(p.definitions))
		if refs_failed != nil {return s, "out of memory"}
		for d, i in p.definitions {observed_refs[i] = {d.id, d.path}}

		fingerprint, _ := get(record, "lockEntryDigest")
		claimed := view.Facts {
			store_root   = text_of(record, "storeRoot"),
			lock_root    = text_of(record, "lockRoot"),
			installation = text_of(record, "installation"),
			lock_name    = lock.file,
			generation   = text_of(record, "packageDigest"),
			name         = text_of(record, "name"),
			version      = text_of(record, "version"),
			kind         = text_of(record, "kind"),
			pin          = text_of(record, "packageDigest"),
			fingerprint  = encode_json(fingerprint),
			workflows    = claimed_refs[:],
		}
		observed := view.Facts {
			store_root   = store_root,
			lock_root    = lock_root,
			installation = installation,
			lock_name    = lock.file,
			generation   = p.digest,
			name         = entry.name,
			version      = text_of(entry.entry, "version"),
			kind         = kind,
			pin          = pin,
			fingerprint  = encode_json(digest_array(entry.fingerprint)),
			workflows    = observed_refs,
		}
		reason := view.compare_facts(claimed, observed)
		if reason != .None {return s, fmt.aprintf("stale installation evidence: %v", reason)}
		if p.manifest.name != entry.name || p.manifest.version != observed.version {
			return s, "stale installation evidence: manifest identity"
		}

		declared := make([dynamic]string)
		for d in p.manifest.dependencies {
			if _, failed := append(&declared, d.name); failed != nil {return s, "out of memory"}
		}
		slice.sort(declared[:])
		if !slice.equal(declared[:], entry.dependencies) {return s, "stale installation evidence: dependencies"}
		installed[at] = {entry.name, kind, text_of(entry.entry, "registry"), text_of(entry.entry, "branch"), true, p.manifest.dependencies}
		issues := 0
		for d in p.definitions {
			required, _ := loop_issues(d.value)
			issues += len(required)
		}
		shapes[at] = {len(p.definitions), issues}
		rows[at] = {entry.name, text_of(entry.entry, "version"), encode_json(entry.entry)}
		captured[at] = {entry.name, text_of(entry.entry, "version"), p.definitions}
		fmt.sbprintf(&stamp, "%q %d %s %s\n%s", entry.name, p.identity.ino, p.digest, string(receipt.bytes), p.inventory)
	}
	states, states_failed := make([]view.State, len(installed))
	if states_failed != nil {return s, "out of memory"}
	for row, i in installed {
		closure := view.dependency_closure(installed, row.name)
		if !closure {return s, fmt.aprintf("unresolved package dependencies: %s", row.name)}
		states[i], _ = view.classify(true, .None, shapes[i][0], closure, shapes[i][1])
	}
	view.sort_rows(rows)
	return Scope_Capture{rows = rows, lock = lock, packages = captured, states = states, present = true, evidence = strings.to_string(stamp)}, ""
}
