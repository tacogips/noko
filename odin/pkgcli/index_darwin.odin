#+build darwin
// `package registry index`: verify every package below ROOT/packages and write
// or check the deterministic index.
package pkgcli

import "core:crypto/sha2"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import idx "../pkgindex"
import reg "../pkgregistry"
import view "../pkgview"

@(private)
INDEX_FILE :: "registry-index.json"
@(private)
INDEX_ROWS :: 100_000
@(private)
RELEASE_LIMIT :: u64(5) << 30
@(private)
AGGREGATE_LIMIT :: u64(256) << 20

@(private)
Release_Base :: struct {
	owner, repo: string,
	wanted:      bool,
}

@(private)
has_markers :: proc(dir: i32) -> (bool, bool) {
	names, ok := list_dir(dir)
	if !ok {return false, false}
	for marker in MARKERS {
		if slice.contains(names, marker) {return true, true}
	}
	return false, true
}

// A child folder, -1 for a plain file or nothing. Other kinds are refused.
@(private)
child_folder :: proc(dir: i32, name: string) -> (i32, bool) {
	m, found := stat_at(dir, name)
	if found == .Absent || (found == .Found && is_reg(m)) {return -1, true}
	if found != .Found || !is_dir(m) {return -1, false}
	fd := open_dir_at(dir, name)
	return fd, fd >= 0
}

// The package root of one candidate folder: itself, its workflow child or none.
@(private)
package_relative :: proc(dir: i32, relative: string) -> (string, string) {
	direct, readable := has_markers(dir)
	if !readable {return "", "cannot read registry folder"}
	wrapped := false
	child, safe := child_folder(dir, "workflow")
	if !safe {return "", "unsafe registry folder"}
	if child >= 0 {
		wrapped, readable = has_markers(child)
		close_fd(child)
		if !readable {return "", "cannot read registry folder"}
	}
	if direct && wrapped {return "", fmt.aprintf("multiple package roots under %s", relative)}
	if direct {return relative, ""}
	if wrapped {return strings.concatenate({relative, "/workflow"}), ""}
	return "", ""
}

@(private)
find_candidates :: proc(dir: i32, prefix: string, out: ^[dynamic]string, visited: ^int) -> string {
	names, ok := list_dir(dir)
	if !ok {return "cannot read registry folder"}
	for name in names {
		if strings.has_prefix(name, ".") {continue}
		visited^ += 1
		if visited^ > INDEX_ROWS {return "registry has too many entries"}
		child, safe := child_folder(dir, name)
		if !safe {return "unsafe registry folder"}
		if child < 0 {continue}
		relative := name if prefix == "" else strings.concatenate({prefix, "/", name})
		found, problem := package_relative(child, relative)
		if problem == "" {
			if found != "" {
				append(out, found)
			} else if prefix == "" && strings.has_prefix(name, "@") {
				problem = find_candidates(child, name, out, visited)
			}
		}
		close_fd(child)
		if problem != "" {return problem}
	}
	return ""
}

// Stream one pinned release asset. An absent asset is not an error.
@(private)
release_digest :: proc(folder, asset: string) -> (digest: string, present: bool, err: string) {
	dir, found := open_dir(folder)
	if found == .Absent {return}
	if found != .Found {return "", false, "unsafe release folder"}
	defer close_fd(dir)
	m, at := stat_at(dir, asset)
	if at == .Absent {return}
	if at != .Found || !is_reg(m) || m.size > RELEASE_LIMIT {return "", false, "unsafe or oversized release archive"}
	fd := i32(posix.openat(posix.FD(dir), cstr(asset), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return "", false, "release archive changed while reading"}
	defer close_fd(fd)
	before, ok := fd_meta(fd)
	if !ok || before != m {return "", false, "release archive changed while reading"}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [32 * 1024]u8
	total: u64
	for {
		n := posix.read(posix.FD(fd), raw_data(chunk[:]), uint(len(chunk)))
		if n < 0 {return "", false, "cannot read release archive"}
		if n == 0 {break}
		total += u64(n)
		if total > m.size {break}
		sha2.update(&ctx, chunk[:int(n)])
	}
	after, still := fd_meta(fd)
	if total != m.size || !still || after != m {return "", false, "release archive changed while reading"}
	out: [32]u8
	sha2.final(&ctx, out[:])
	return view.hex_text(out[:], "sha256:"), true, ""
}

// The typed manifest of an already validated package.
@(private)
typed_manifest :: proc(path: string) -> (Value, bool) {
	dir, found := open_dir(path)
	if found != .Found {return {}, false}
	defer close_fd(dir)
	data, _, result := read_at(dir, NOKO_MANIFEST, MANIFEST_LIMIT)
	if result == .Absent {data, _, result = read_at(dir, "riela-package.json", MANIFEST_LIMIT)}
	if result != .Found {return {}, false}
	raw, ok := parse_json(data)
	if !ok {return {}, false}
	return normalize_object(raw, MANIFEST_FIELDS)
}

@(private)
list_of :: proc(v: Value, key: string) -> []Value {
	x, ok := get(v, key)
	return x.items if ok && x.kind == .Array else nil
}

@(private)
add_backends :: proc(out: ^[dynamic]Value, seen: ^map[string]bool, selection: Value) {
	for backend in list_of(selection, "backends") {
		key := strings.to_lower(backend.s)
		if key in seen^ {continue}
		seen^[key] = true
		append(out, backend)
	}
}

// Fields are added in the historical typed order.
@(private)
package_row :: proc(manifest: Value, p: Package, directory, archive_url, archive_sha: string) -> Value {
	f: Fields
	field(&f, "name", str(p.manifest.name))
	field(&f, "directory", str(directory))
	if archive_url != "" {
		field(&f, "archiveURL", str(archive_url))
		field(&f, "archiveSHA256", str(archive_sha))
	}
	field(&f, "version", str(p.manifest.version))
	field(&f, "kind", str("workflow"))
	details, _ := get(manifest, "workflow")
	for key in ([]string{"title", "description"}) {
		if x, ok := get(manifest, key); ok {
			field(&f, key, x)
		} else if y, has := get(details, key); has {
			field(&f, key, y)
		}
	}
	field(&f, "tags", array(list_of(manifest, "tags")))
	backends := make([dynamic]Value)
	seen := make(map[string]bool)
	for backend in list_of(manifest, "backends") {
		seen[strings.to_lower(backend.s)] = true
		append(&backends, backend)
	}
	add_backends(&backends, &seen, details)
	for selection in list_of(manifest, "workflows") {add_backends(&backends, &seen, selection)}
	field(&f, "backends", array(backends[:]))
	workflow: Fields
	if x, ok := get(manifest, "workflowDirectory"); ok {field(&workflow, "directory", x)}
	field(&f, "workflow", ordered(workflow))

	by_file := slice.clone(p.definitions)
	slice.sort_by(by_file, proc(a, b: Definition) -> bool {return a.path < b.path})
	ids := make([dynamic]Value)
	for d in by_file {append(&ids, str(d.id))}
	field(&f, "workflowIds", array(ids[:]))

	environment := make([dynamic]Value)
	for x in list_of(manifest, "environmentVariables") {
		if x.kind == .String || flag_true(x, "required") {append(&environment, x)}
	}
	field(&f, "requiredEnvironment", array(environment[:]))
	field(&f, "dependencies", array(list_of(manifest, "dependencies")))
	if x, ok := get(manifest, "checksum"); ok {field(&f, "checksum", x)}
	if x, ok := get(manifest, "checksumAlgorithm"); ok {field(&f, "checksumAlgorithm", x)}

	integrity: Fields
	field(&integrity, "algorithm", str("sha256"))
	field(&integrity, "format", str("noko-pkg-sha256-v1"))
	field(&integrity, "digest", str(p.digest))
	declared, _ := get(manifest, "integrity")
	if x, ok := get(declared, "signatures"); ok {field(&integrity, "signatures", x)}
	field(&f, "integrity", object(integrity.keys[:], integrity.items[:]))
	field(&f, "plugins", array(nil))
	field(&f, "addons", array(nil))
	return ordered(f)
}

@(private)
row_before :: proc(a, b: Value) -> bool {
	x, y := text_of(a, "name"), text_of(b, "name")
	if x != y {return x < y}
	return text_of(a, "directory") < text_of(b, "directory")
}

// Rows of every package below root/packages, sorted by name and directory.
// The stamp names all evidence that must be unchanged before use.
@(private)
gather_packages :: proc(root: string, release: Release_Base, stamp: ^strings.Builder) -> ([]Value, string) {
	packages, found := open_dir(join(root, "packages"))
	if found != .Found {return nil, "registry has no readable packages folder"}
	defer close_fd(packages)
	candidates := make([dynamic]string)
	visited := 0
	if problem := find_candidates(packages, "", &candidates, &visited); problem != "" {return nil, problem}
	rows := make([dynamic]Value)
	for relative in candidates {
		directory := strings.concatenate({"packages/", relative})
		path := join(root, directory)
		p, problem := validate_package(path)
		if problem != "" {return nil, fmt.aprintf("invalid package %s: %s", directory, problem)}
		manifest, typed := typed_manifest(path)
		if !typed {return nil, "package changed while reading"}
		url, digest: string
		if release.wanted {
			version := p.manifest.version
			if !idx.safe_version(version) {return nil, "invalid release package or version"}
			asset := idx.asset_name(p.manifest.name, version)
			sha, present, unsafe := release_digest(join(join(root, "releases/download"), version), asset)
			if unsafe != "" {return nil, unsafe}
			if present {url, digest = idx.release_url(release.owner, release.repo, version, asset), sha}
		}
		row := package_row(manifest, p, directory, url, digest)
		fmt.sbprintf(stamp, "%q %d %s %s\n%s", directory, p.identity.ino, p.digest, digest, p.inventory)
		append(&rows, row)
	}
	slice.sort_by(rows[:], row_before)
	return rows[:], ""
}

@(private)
Indexing :: struct {
	root, id, url: string,
	has_url:       bool,
	release:       Release_Base,
	explicit:      bool,
}

// Any refused allocation of the walk or the encoding refuses the whole index:
// a shortened row or list would otherwise be written as the registry's index.
@(private)
generate_index :: proc(x: ^Indexing, limit: u64 = MANIFEST_LIMIT) -> (content, evidence, err: string) {
	// lifetime: latch is this frame; every container using it dies with the call.
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	stamp := strings.builder_make()
	rows, problem := gather_packages(x.root, x.release, &stamp)
	if latch.failed {return "", "", SNAPSHOT_MEMORY}
	if problem != "" {return "", "", problem}
	registry: Fields
	field(&registry, "id", str(x.id))
	if x.has_url {field(&registry, "url", str(x.url))}
	top: Fields
	field(&top, "schemaVersion", Value{kind = .Int, s = "1"})
	field(&top, "registry", ordered(registry))
	field(&top, "packages", array(rows))
	// The default file sorts every key. An explicit file keeps typed order.
	content = strings.concatenate({encode_json(ordered(top), true, x.explicit), "\n"})
	// A shortened content must not pass the limit, and an oversized one is not
	// copied into the evidence.
	if latch.failed {return "", "", SNAPSHOT_MEMORY}
	if u64(len(content)) > limit {return "", "", "registry index exceeds its output limit"}
	evidence = index_evidence(strings.to_string(stamp), content)
	if latch.failed {return "", "", SNAPSHOT_MEMORY}
	return
}

@(private = "file")
index_evidence :: proc(stamp, content: string) -> string {
	return strings.concatenate({stamp, content})
}

@(private)
index_current :: proc(data: rawptr) -> string {
	_, evidence, err := generate_index((^Indexing)(data))
	return strings.concatenate({"!", err}) if err != "" else evidence
}

@(private)
run_registry_index :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) != 1 {return failure("expected one package argument")}
	x := Indexing {
		id       = c.registry if c.has_registry else "local",
		url      = c.registry_url,
		has_url  = c.has_url,
		explicit = c.has_destination,
	}
	if !view.valid_registry_id(x.id) {return failure("invalid registry identity or URL")}
	if c.has_url {
		owner, repo, ok := reg.github_parts(c.registry_url)
		if !ok {return failure("invalid registry identity or URL")}
		x.release = {owner, repo, true}
	}
	problem: string
	x.root, problem = typed_path(cwd, c.operands[0])
	if problem != "" {return failure(problem)}
	destination := join(x.root, INDEX_FILE)
	if c.has_destination {
		destination, problem = typed_path(cwd, c.destination)
		if problem != "" {return failure(problem)}
	}
	content, evidence, err := generate_index(&x)
	if err != "" {return failure(err)}
	target, unsafe := open_target(destination, false)
	defer close_fd(target.parent)
	if unsafe != "" {return failure(unsafe)}
	if target.parent >= 0 {
		for folder in ([]string{"packages", "releases"}) {
			source, found := open_dir(join(x.root, folder))
			if found != .Found {continue}
			m, ok := fd_meta(source)
			close_fd(source)
			if !ok || inside(target.parent, m) {return failure("destination is inside the registry sources")}
		}
	}
	if c.check && c.has_destination {
		present, _ := destination_generation(target)
		if present == "" {return failure("cannot read registry index")}
	}
	refused := commit_write(
		target,
		{
			kind = .Index_File if c.has_destination else .Index_Default,
			check = c.check,
			overwrite = true,
			captured = evidence,
			content = content,
			data = &x,
			current = index_current,
		},
	)
	if refused != "" {return failure(refused)}
	return 0, "", ""
}
