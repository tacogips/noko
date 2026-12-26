#+build darwin
// A registry checkout with a `packages` folder and no index. Only manifests and
// selected workflow definitions are read; no package file is run or hashed.
// Contract: docs/migration/noko-plugin-catalog.md
package nodecataloglocal

import nc ".."
import "../../pkgview"
import "core:strings"
import "core:sys/posix"

@(private)
NOKO_MANIFEST :: "noko-package.json"
@(private)
RIELA_MANIFEST :: "riela-package.json"
@(private)
NATIVE_KIND :: "native-bundle"

@(private)
load_unpacked :: proc(c: ^nc.Collector, registry: string, root: posix.FD, total: ^int) -> nc.Error {
	packages, found := open_dir(root, "packages") or_return
	if !found {
		return .Io
	}
	defer posix.close(packages)
	names := list_dir(packages) or_return
	for name in names {
		load_candidate(c, registry, packages, "", name, total) or_return
	}
	return .None
}

// A directory entry of `packages` or of a scope. Regular files are skipped,
// anything else than a directory is refused.
@(private)
candidate_dir :: proc(parent: posix.FD, name: string) -> (fd: posix.FD, present: bool, err: nc.Error) {
	st, found := stat_name(parent, name) or_return
	if !found {
		return -1, false, .Io
	}
	if posix.S_ISREG(st.st_mode) {
		return -1, false, .None
	}
	if !posix.S_ISDIR(st.st_mode) {
		return -1, false, .Unsafe_Path
	}
	fd, present = open_dir(parent, name) or_return
	if !present {
		return -1, false, .Io
	}
	return fd, true, .None
}

@(private)
has_entry :: proc(dir: posix.FD, name: string) -> (present: bool, err: nc.Error) {
	_, present = stat_name(dir, name) or_return
	return present, .None
}

@(private)
package_root :: proc(dir: posix.FD) -> (yes: bool, err: nc.Error) {
	for marker in ([]string{NOKO_MANIFEST, RIELA_MANIFEST, PLUGIN_MANIFEST}) {
		if has_entry(dir, marker) or_return {
			return true, .None
		}
	}
	return false, .None
}

// scope is "" for a direct child of `packages`, else the `@name` folder.
@(private)
load_candidate :: proc(c: ^nc.Collector, registry: string, parent: posix.FD, scope, name: string, total: ^int) -> nc.Error {
	if strings.has_prefix(name, ".") {
		return .None
	}
	dir, present := candidate_dir(parent, name) or_return
	if !present {
		return .None
	}
	defer posix.close(dir)
	relative, joined_error := strings.concatenate({scope, scope == "" ? "" : "/", name})
	if joined_error != nil {
		return .Out_Of_Memory
	}

	direct := package_root(dir) or_return
	child: posix.FD = -1
	defer if child >= 0 {
		posix.close(child)
	}
	wrapped := false
	st, found := stat_name(dir, "workflow") or_return
	if found && posix.S_ISLNK(st.st_mode) {
		return .Unsafe_Path
	}
	if found && posix.S_ISDIR(st.st_mode) {
		opened, ok := open_dir(dir, "workflow") or_return
		if !ok {
			return .Io
		}
		child = opened
		wrapped = package_root(child) or_return
	}
	switch {
	case direct && wrapped:
		return .Invalid_Package
	case direct:
		return load_package(c, registry, dir, relative, "", total)
	case wrapped:
		return load_package(c, registry, child, relative, "/workflow", total)
	}
	if scope == "" && strings.has_prefix(name, "@") {
		children := list_dir(dir) or_return
		for entry in children {
			load_candidate(c, registry, dir, name, entry, total) or_return
		}
	}
	return .None
}

// A member that is absent or JSON null.
@(private)
declared :: proc(doc: Value, key: string) -> (Value, bool) {
	value, present := member(doc, key)
	return value, present && value.kind != .Null
}

@(private)
text_member :: proc(doc: Value, key: string) -> (text: string, present: bool, err: nc.Error) {
	value, found := declared(doc, key)
	if !found {
		return "", false, .None
	}
	if value.kind != .String {
		return "", false, .Invalid_Package
	}
	return value.text, true, .None
}

// Whether a list member declares a native executable under `key`.
@(private)
lists_native :: proc(list: Value, key: string) -> bool {
	if list.kind != .Array {
		return false
	}
	for item in list.items {
		kind, found := member(item, key)
		if found && kind.kind == .String && kind.text == NATIVE_KIND {
			return true
		}
	}
	return false
}

@(private)
native_manifest :: proc(doc: Value) -> bool {
	for key in ([]string{"plugins", "addons"}) {
		list, _ := member(doc, key)
		if list.kind != .Array {
			continue
		}
		for item in list.items {
			execution, found := member(item, "execution")
			if !found {
				continue
			}
			kind, has_kind := member(execution, "kind")
			if has_kind && kind.kind == .String && kind.text == NATIVE_KIND {
				return true
			}
		}
	}
	dependencies, _ := member(doc, "dependencies")
	if dependencies.kind != .Array {
		return false
	}
	for dependency in dependencies.items {
		for key in ([]string{"plugins", "addons"}) {
			list, _ := member(dependency, key)
			if lists_native(list, "executionKind") {
				return true
			}
		}
	}
	return false
}

// One selection string as the directory below the workflow base, "" for the base.
@(private)
selected_directory :: proc(path: string) -> (directory: string, ok: bool) {
	if !pkgview.safe_relative(path, true) {
		return "", false
	}
	if path == "." || path == "workflow.json" {
		return "", true
	}
	return strings.trim_suffix(path, "/workflow.json"), true
}

// The distinct workflow directories of one manifest, relative to base. The
// base itself is selected when no string selects anything.
@(private)
selections :: proc(doc: Value) -> (out: []string, err: nc.Error) {
	// Every growth is checked: a dropped value or directory would select another
	// workflow without saying so.
	paths, paths_error := make([dynamic]string)
	seen := make(map[string]bool) // no storage until the first insert
	values, values_error := make([dynamic]Value)
	if paths_error != nil || values_error != nil {
		return nil, .Out_Of_Memory
	}
	if single, found := declared(doc, "workflow"); found {
		if single.kind != .String && single.kind != .Object {
			return nil, .Invalid_Package
		}
		if _, append_error := append(&values, single); append_error != nil {
			return nil, .Out_Of_Memory
		}
	}
	if list, found := declared(doc, "workflows"); found {
		if list.kind != .Array {
			return nil, .Invalid_Package
		}
		if len(list.items) >= MAX_ENTRIES {
			return nil, .Limit
		}
		for item in list.items {
			if item.kind != .String && item.kind != .Object {
				return nil, .Invalid_Package
			}
			if _, append_error := append(&values, item); append_error != nil {
				return nil, .Out_Of_Memory
			}
		}
	}
	for value in values {
		if value.kind != .String {
			continue
		}
		directory, ok := selected_directory(value.text)
		if !ok {
			return nil, .Invalid_Package
		}
		if directory not_in seen {
			if _, insert_error := map_insert(&seen, directory, true); insert_error != nil {
				return nil, .Out_Of_Memory
			}
			if _, append_error := append(&paths, directory); append_error != nil {
				return nil, .Out_Of_Memory
			}
		}
	}
	if len(paths) == 0 {
		if _, append_error := append(&paths, ""); append_error != nil {
			return nil, .Out_Of_Memory
		}
	}
	// safety: the slice lives in the request arena of `load` and is never deleted.
	return paths[:], .None
}

// The one ID of `<base>/<directory>/workflow.json` below the package.
@(private)
definition_id :: proc(dir: posix.FD, base, directory: string, total: ^int) -> (id: string, err: nc.Error) {
	parts, parts_error := make([dynamic]string)
	if parts_error != nil {
		return "", .Out_Of_Memory
	}
	for path in ([]string{base, directory}) {
		if path == "" || path == "." {
			continue
		}
		rest := path
		for part in strings.split_iterator(&rest, "/") {
			if _, append_error := append(&parts, part); append_error != nil {
				return "", .Out_Of_Memory
			}
		}
	}
	folder, found := open_chain(dir, parts[:]) or_return
	if !found {
		return "", .Invalid_Package
	}
	defer posix.close(folder)
	doc, present := load_document(folder, "workflow.json", total, .Invalid_Package) or_return
	if !present {
		return "", .Invalid_Package
	}
	first, has_first := member(doc, "id")
	second, has_second := member(doc, "workflowId")
	if has_first == has_second {
		return "", .Invalid_Package
	}
	chosen := has_first ? first : second
	if chosen.kind != .String || !pkgview.valid_workflow_id(chosen.text) {
		return "", .Invalid_Package
	}
	return chosen.text, .None
}

@(private)
load_package :: proc(c: ^nc.Collector, registry: string, dir: posix.FD, relative, wrapper: string, total: ^int) -> nc.Error {
	noko := has_entry(dir, NOKO_MANIFEST) or_return
	riela := has_entry(dir, RIELA_MANIFEST) or_return
	if noko && riela {
		return .Invalid_Package
	}
	if !noko && !riela {
		// A plugin manifest alone contributes no workflow ID.
		return .None
	}
	doc, present := load_document(dir, noko ? NOKO_MANIFEST : RIELA_MANIFEST, total, .Invalid_Package) or_return
	if !present {
		return .Io
	}
	name, has_name := text_member(doc, "name") or_return
	if !has_name || !pkgview.valid_package_name(name) {
		return .Invalid_Package
	}
	version, has_version := text_member(doc, "version") or_return
	versioned := has_version && strings.trim_space(version) != ""
	// A present version must not be blank, and a Noko manifest needs one.
	if has_version && !versioned || noko && !versioned {
		return .Invalid_Package
	}
	kind, has_kind := text_member(doc, "kind") or_return
	if has_kind && kind != "workflow" && kind != "plugin" && kind != "node-addon" {
		return .Invalid_Package
	}
	base, has_base := text_member(doc, "workflowDirectory") or_return
	if has_base && !pkgview.safe_relative(base, true) {
		return .Invalid_Package
	}

	ids, ids_error := make([dynamic]string)
	if ids_error != nil {
		return .Out_Of_Memory
	}
	if !has_kind || kind == "workflow" {
		directories := selections(doc) or_return
		seen := make(map[string]bool)
		for directory in directories {
			id := definition_id(dir, base, directory, total) or_return
			if id in seen {
				return .Invalid_Package
			}
			if _, insert_error := map_insert(&seen, id, true); insert_error != nil {
				return .Out_Of_Memory
			}
			if _, append_error := append(&ids, id); append_error != nil {
				return .Out_Of_Memory
			}
		}
	}
	if native_manifest(doc) {
		if noko {
			return .Invalid_Package
		}
		clear(&ids)
	}
	if !versioned {
		clear(&ids)
	}
	if len(ids) == 0 {
		if inferred := base_name(base); inferred != "" {
			if !nc.valid_id(inferred) {
				return .Invalid_Package
			}
			if _, append_error := append(&ids, inferred); append_error != nil {
				return .Out_Of_Memory
			}
		}
	}
	directory, joined_error := strings.concatenate({"packages/", relative, wrapper})
	if joined_error != nil {
		return .Out_Of_Memory
	}
	if !nc.add_package(c, registry, name, directory, ids[:]) {
		return c.error
	}
	return .None
}
