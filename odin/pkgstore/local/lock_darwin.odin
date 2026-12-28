#+build darwin
// Canonical JSON, the lockfile and admission receipts. The encodings here are
// the ones pkgcli admits for `package list` and `status`.
package pkgstore_local

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import reg "../../pkgregistry"
import view "../../pkgview"

@(private)
write_json_string :: proc(b: ^strings.Builder, s: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"': strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\b': strings.write_string(b, "\\b")
		case '\t': strings.write_string(b, "\\t")
		case '\n': strings.write_string(b, "\\n")
		case '\f': strings.write_string(b, "\\f")
		case '\r': strings.write_string(b, "\\r")
		case:
			if c < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, HEX[c >> 4])
				strings.write_byte(b, HEX[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
write_value :: proc(b: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null: strings.write_string(b, "null")
	case json.Integer: fmt.sbprintf(b, "%d", x)
	case json.Float: fmt.sbprintf(b, "%v", x)
	case json.Boolean: strings.write_string(b, "true" if x else "false")
	case json.String: write_json_string(b, x)
	case json.Array:
		strings.write_byte(b, '[')
		for item, i in x {
			if i > 0 {strings.write_byte(b, ',')}
			write_value(b, item)
		}
		strings.write_byte(b, ']')
	case json.Object:
		strings.write_byte(b, '{')
		for key, i in sorted_keys(x) {
			if i > 0 {strings.write_byte(b, ',')}
			write_json_string(b, key)
			strings.write_byte(b, ':')
			write_value(b, x[key])
		}
		strings.write_byte(b, '}')
	case:
		strings.write_string(b, "null")
	}
}

// Compact JSON with sorted object keys.
@(private)
canonical :: proc(v: json.Value) -> string {
	b := strings.builder_make()
	write_value(&b, v)
	return strings.to_string(b)
}

@(private)
sorted_keys :: proc(o: json.Object) -> []string {
	keys := make([dynamic]string)
	for key in o {append(&keys, key)}
	slice.sort(keys[:])
	return keys[:]
}

@(private)
parse_document :: proc(data: []u8) -> (json.Object, bool) {
	if !json.is_valid(data, .JSON, true) {return nil, false}
	v, err := json.parse(data, .JSON, true)
	if err != nil {return nil, false}
	o, ok := v.(json.Object)
	return o, ok
}

@(private)
text_member :: proc(o: json.Object, key: string) -> string {
	s, ok := o[key].(json.String)
	return s if ok else ""
}

@(private)
object_member :: proc(o: json.Object, key: string) -> json.Object {
	x, ok := o[key].(json.Object)
	return x if ok else nil
}

@(private)
hex_sha256 :: proc(data: []u8) -> string {
	digest := view.sha256_raw(data)
	return view.hex_text(digest[:], "")
}

@(private)
text_array :: proc(values: []string) -> json.Array {
	out := make(json.Array)
	for value in values {append(&out, json.String(value))}
	return out
}

@(private)
digest_values :: proc(data: string) -> json.Array {
	out := make(json.Array)
	digest := view.sha256_raw(transmute([]u8)data)
	for byte_value in digest {append(&out, json.Integer(byte_value))}
	return out
}

// One admitted lockfile entry. raw is kept so rewrites preserve every field.
@(private)
Entry :: struct {
	name, version, digest, registry: string,
	source_kind, reference:          string,
	revision, branch, archive_digest: string, // of a GitHub source, "" otherwise
	dependencies:                    []string, // sorted
	raw:                             json.Object,
}

@(private)
Lockfile :: struct {
	present: bool,
	name:    string, // the winning file
	bytes:   []u8,
	entries: []Entry, // sorted by name
	digest:  string, // of the canonical document, "" when absent
}

@(private)
lock_entry :: proc(key: string, value: json.Value) -> (e: Entry, ok: bool) {
	e.raw = value.(json.Object) or_return
	e.name = text_member(e.raw, "name")
	e.version = text_member(e.raw, "version")
	e.registry = text_member(e.raw, "registry")
	if e.name != key || !view.valid_package_name(e.name) || e.version == "" {return e, false}
	if text_member(e.raw, "kind") != "workflow" {return e, false}
	source := object_member(e.raw, "source")
	e.source_kind, e.reference = text_member(source, "kind"), text_member(source, "reference")
	switch e.source_kind {
	case KIND_SOURCE, KIND_ARCHIVE, KIND_INSTALLED, KIND_REGISTRY, KIND_GITHUB:
	case: return e, false
	}
	e.revision = text_member(source, "gitRevision")
	e.branch = text_member(e.raw, "branch")
	algorithm, has_algorithm := source["archiveDigestAlgorithm"]
	pin, has_pin := source["archiveDigest"]
	if has_algorithm || has_pin || (e.source_kind == KIND_REGISTRY && remote_source(e.reference)) {
		method, typed_method := algorithm.(json.String)
		raw, typed_pin := pin.(json.String)
		if !has_algorithm || !has_pin || !typed_method || !typed_pin || method != "sha256" ||
		   !view.valid_sha256(raw) {return e, false}
		switch e.source_kind {
		case KIND_ARCHIVE:
			// Earlier Noko versions also sealed local archives by wire digest.
			if e.reference == "" || remote_source(e.reference) {return e, false}
		case KIND_REGISTRY:
			if e.revision != "" || e.branch != "" ||
			   reg.locked_release(e.registry, e.name, e.version, e.reference, raw, 1).purpose != .Release {
				return e, false
			}
		case:
			return e, false
		}
		e.archive_digest = raw
	}
	integrity := object_member(e.raw, "integrity")
	e.digest = text_member(integrity, "digest")
	if text_member(integrity, "format") != DIGEST_FORMAT || !view.valid_sha256(e.digest) {return e, false}
	names := make([dynamic]string)
	if listed, has := e.raw["dependencies"]; has {
		items := listed.(json.Array) or_return
		for item in items {
			name := item.(json.String) or_return
			if !view.valid_package_name(name) {return e, false}
			append(&names, name)
		}
		if len(names) != len(items) {return e, false}
	}
	slice.sort(names[:])
	e.dependencies = names[:]
	return e, true
}

@(private)
registry_release :: proc(e: Entry) -> bool {
	return e.source_kind == KIND_REGISTRY && e.archive_digest != ""
}

// The winning lockfile as bytes: noko-lock.json wins over riela-lock.json.
@(private)
read_lock_raw :: proc(lock_root: string) -> (name: string, data: []u8, err: string) {
	dir, found := open_dir(lock_root)
	if found == .Absent {return "", nil, ""}
	if found != .Found {return "", nil, "unsafe lock root"}
	defer close_fd(dir)
	for candidate in ([]string{LOCKFILE_NAME, LEGACY_LOCKFILE_NAME}) {
		bytes, result := read_at(dir, candidate)
		if result == .Absent {continue}
		if result != .Found {return "", nil, "unreadable lockfile"}
		return candidate, bytes, ""
	}
	return "", nil, ""
}

// "" while the winning lockfile is the one before was read from.
@(private)
lock_unchanged :: proc(paths: Paths, before: Lockfile) -> string {
	name, data, problem := read_lock_raw(paths.lock_root)
	if problem != "" {return problem}
	if (name != "") != before.present || name != before.name || string(data) != string(before.bytes) {
		return "package store changed; retry"
	}
	return ""
}

// A malformed winner is refused.
@(private)
read_lockfile :: proc(lock_root: string) -> (l: Lockfile, err: string) {
	name, data, problem := read_lock_raw(lock_root)
	if problem != "" || name == "" {return l, problem}
	root, ok := parse_document(data)
	if !ok {return l, "malformed lockfile"}
	version, is_number := root["lockfileVersion"].(json.Integer)
	packages := object_member(root, "packages")
	if len(root) != 3 || !is_number || version != 1 || packages == nil && !has_object(root, "packages") {
		return l, "unsupported lockfile"
	}
	keys := sorted_keys(packages)
	if len(keys) != len(packages) {return l, OUT_OF_MEMORY}
	entries, failed := make([]Entry, len(keys))
	if failed != nil {return l, OUT_OF_MEMORY}
	for key, i in keys {
		entry, good := lock_entry(key, packages[key])
		if !good {return l, "unsupported lockfile entry"}
		entries[i] = entry
	}
	return Lockfile{true, name, data, entries, hex_sha256(transmute([]u8)canonical(root))}, ""
}

// An empty object may be a nil map, so presence is checked separately.
@(private)
has_object :: proc(o: json.Object, key: string) -> bool {
	_, ok := o[key].(json.Object)
	return ok
}

@(private)
find_entry :: proc(l: Lockfile, name: string) -> (Entry, bool) {
	for e in l.entries {
		if e.name == name {return e, true}
	}
	return {}, false
}

@(private)
lock_bytes :: proc(entries: []Entry) -> []u8 {
	packages := make(json.Object)
	for e in entries {packages[e.name] = e.raw}
	if len(packages) != len(entries) {return nil}
	root := make(json.Object)
	root["lockfileVersion"] = json.Integer(1)
	root["generatedBy"] = json.String("noko")
	root["packages"] = packages
	text := canonical(root)
	return transmute([]u8)text
}

// The entry digest pkgcli computes: non-null members, sorted dependencies and
// plugins, and both lists present.
@(private)
entry_fingerprint :: proc(e: Entry) -> json.Array {
	out := make(json.Object)
	for key, value in e.raw {
		if _, null := value.(json.Null); null {continue}
		if key == "addons" {continue}
		out[key] = value
	}
	plugins := make(json.Array)
	listed, has := e.raw["plugins"].(json.Array)
	if !has {listed, has = e.raw["addons"].(json.Array)}
	if has {
		for item in listed {append(&plugins, item)}
	}
	out["plugins"] = plugins
	out["dependencies"] = text_array(e.dependencies)
	source := make(json.Object)
	for key, value in object_member(e.raw, "source") {
		if _, null := value.(json.Null); !null {source[key] = value}
	}
	out["source"] = source
	integrity := make(json.Object)
	for key, value in object_member(e.raw, "integrity") {
		if _, null := value.(json.Null); !null {integrity[key] = value}
	}
	if !("algorithm" in integrity) {integrity["algorithm"] = json.String("sha256")}
	out["integrity"] = integrity
	return digest_values(canonical(out))
}

@(private)
new_entry :: proc(name, version, digest, registry, source_kind, reference: string, dependencies: []string, revision := "", branch := "", archive_digest := "") -> Entry {
	integrity := make(json.Object)
	integrity["algorithm"] = json.String("sha256")
	integrity["format"] = json.String(DIGEST_FORMAT)
	integrity["digest"] = json.String(digest)
	source := make(json.Object)
	source["kind"] = json.String(source_kind)
	source["reference"] = json.String(reference)
	if revision != "" {source["gitRevision"] = json.String(revision)}
	if archive_digest != "" {
		source["archiveDigestAlgorithm"] = json.String("sha256")
		source["archiveDigest"] = json.String(archive_digest)
	}
	names := slice.clone(dependencies)
	slice.sort(names)
	raw := make(json.Object)
	raw["name"] = json.String(name)
	raw["version"] = json.String(version)
	raw["kind"] = json.String("workflow")
	if registry != "" {raw["registry"] = json.String(registry)}
	if branch != "" {raw["branch"] = json.String(branch)}
	raw["source"] = source
	raw["integrity"] = integrity
	raw["dependencies"] = text_array(names)
	raw["plugins"] = make(json.Array)
	return Entry{name, version, digest, registry, source_kind, reference, revision, branch, archive_digest, names, raw}
}

Workflow :: struct {
	id, path: string,
	bytes:    []u8,
}

@(private)
receipt_bytes :: proc(paths: Paths, e: Entry, workflows: []Workflow) -> []u8 {
	refs := make(json.Array)
	for w in workflows {
		ref := make(json.Object)
		ref["id"] = json.String(w.id)
		ref["relativePath"] = json.String(w.path)
		append(&refs, ref)
	}
	record := make(json.Object)
	record["storeRoot"] = json.String(paths.store_root)
	record["lockRoot"] = json.String(paths.lock_root)
	record["installation"] = json.String(join(paths.store_root, view.installed_key(e.name)))
	record["name"] = json.String(e.name)
	record["version"] = json.String(e.version)
	record["kind"] = json.String("workflow")
	record["packageDigest"] = json.String(e.digest)
	record["lockEntryDigest"] = entry_fingerprint(e)
	record["workflows"] = refs
	record["plugin"] = json.Null(nil)
	envelope := make(json.Object)
	envelope["schemaVersion"] = json.Integer(1)
	envelope["digest"] = digest_values(canonical(record))
	envelope["record"] = record
	text := canonical(envelope)
	return transmute([]u8)text
}
