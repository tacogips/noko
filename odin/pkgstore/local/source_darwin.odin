#+build darwin
// Package acquisition: directories, archives, local registry roots and GitHub
// snapshots. This package opens no connection: the snapshot download is an
// injected service. Every candidate is admitted by the injected package service
// before use.
package pkgstore_local

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import zip "../../pkgarchive"
import reg "../../pkgregistry"
import view "../../pkgview"

// Manifest facts of an already validated tree.
@(private)
Tree_Info :: struct {
	name, version: string,
	dependencies:  []string,
	requirements: []view.Dependency,
	workflows:     []Workflow, // sorted by id
}

@(private)
Candidate :: struct {
	using info:                Tree_Info,
	digest:                    string,
	tree:                      string, // directory holding the validated files
	source_kind, reference:    string,
	registry, archive_digest:  string,
	revision, branch:          string, // of a GitHub source, "" otherwise
}

// A snapshot of one exact commit that this command already downloaded.
@(private)
Fetched :: struct {
	owner, repository, revision, path: string,
}

@(private)
Stage :: struct {
	path:     string,
	id:       Identity,
	retained: bool, // holds something this command cannot own: never removed
}

// A directory this command made, or left, and cannot account for. Its name is
// recorded before it is made, so reporting it needs no memory. It is never
// removed here: what is at the name may belong to someone else.
@(private)
Residual :: struct {
	path:   [posix.PATH_MAX]u8,
	length: int,
	left:   bool,
}

// Record the name of the next directory. false, before anything is made, when it
// cannot be reported or an earlier one is already left.
@(private)
expect_residual :: proc(w: ^Work, path: string) -> bool {
	if w.residual.left || path == "" || len(path) > len(w.residual.path) {return false}
	w.residual.length = copy(w.residual.path[:], path)
	return true
}

@(private)
keep_residual :: proc(w: ^Work) {
	w.residual.left = true
	w.recovery = true
}

// One command. Private staging folders are removed when it ends.
@(private)
Work :: struct {
	env:       Env,
	services:  Services,
	stages:    [dynamic]Stage,
	fetched:   [dynamic]Fetched,
	release: Release_Evidence,
	strict:    Strict,
	probe:     Probe,
	committed: bool, // the store, a destination or the database changed
	unsynced:  bool, // a store change whose database reconcile failed
	// An interrupted or unconfirmed change may need recovery. Set by the effect
	// that leaves it in doubt and cleared only by verified cleanup.
	recovery:  bool,
	residual:  Residual,
	receipt_limit: int, // tests lower the receipt size bound; 0 is DOCUMENT_LIMIT
	// lifetime: owned by the caller of the command. nil unless the install is guarded.
	observed:  ^Observed_Offer,
}

@(private)
work_destroy :: proc(w: ^Work) {
	for stage in w.stages {
		if stage.retained {continue}
		parent, leaf := parent_of(stage.path)
		dir, found := open_dir(parent)
		if found != .Found {continue}
		storage: Path_Buffer
		_ = remove_owned(dir, leaf, stage.id, fmt.bprintf(storage[:], "%s.gone", leaf))
		close_fd(dir)
	}
}

@(private)
read_manifest :: proc(tree: string) -> (json.Object, string) {
	for name in ([]string{MANIFEST_NAME, LEGACY_MANIFEST_NAME}) {
		data, result := read_path(join(tree, name))
		if result == .Absent {continue}
		if result != .Found {return nil, "unreadable package manifest"}
		o, ok := parse_document(data)
		if !ok {return nil, "malformed package manifest"}
		return o, ""
	}
	return nil, "missing manifest"
}

// The same workflow selection the package validator applies.
@(private)
selections :: proc(manifest: json.Object) -> []string {
	base := text_member(manifest, "workflowDirectory")
	if base == "." {base = ""}
	out := make([dynamic]string)
	items := make([dynamic]json.Value)
	if one, has := manifest["workflow"]; has {append(&items, one)}
	if many, has := manifest["workflows"].(json.Array); has {
		for item in many {append(&items, item)}
	}
	for item in items {
		path, is_text := item.(json.String)
		if !is_text {continue}
		part := "" if path == "." || path == DEFINITION_NAME else strings.trim_suffix(path, "/" + DEFINITION_NAME)
		joined := part
		if part == "" {
			joined = base
		} else if base != "" {
			joined = join(base, part)
		}
		if !slice.contains(out[:], joined) {append(&out, joined)}
	}
	if len(out) == 0 {append(&out, base)}
	return out[:]
}

@(private)
read_tree :: proc(tree: string) -> (info: Tree_Info, err: string) {
	manifest, problem := read_manifest(tree)
	if problem != "" {return info, problem}
	info.name, info.version = text_member(manifest, "name"), text_member(manifest, "version")
	dependencies := make([dynamic]string)
	requirements := make([dynamic]view.Dependency)
	if listed, has := manifest["dependencies"].(json.Array); has {
		for item in listed {
			need: view.Dependency
			#partial switch x in item {
			case json.String: need.name = x
			case json.Object: need = {text_member(x, "packageId"), text_member(x, "kind"),
			                         text_member(x, "registry"), text_member(x, "branch")}
			case: continue
			}
			if _, err := append(&dependencies, need.name); err != nil {return info, OUT_OF_MEMORY}
			if _, err := append(&requirements, need); err != nil {return info, OUT_OF_MEMORY}
		}
	}
	slice.sort(dependencies[:])
	info.dependencies, info.requirements = dependencies[:], requirements[:]
	workflows := make([dynamic]Workflow)
	for directory in selections(manifest) {
		path := join(tree, DEFINITION_NAME) if directory == "" else join(join(tree, directory), DEFINITION_NAME)
		data, result := read_path(path)
		if result != .Found {return info, "missing workflow definition"}
		definition, ok := parse_document(data)
		if !ok {return info, "malformed workflow definition"}
		append(&workflows, Workflow{text_member(definition, "id"), directory, data})
	}
	slice.sort_by(workflows[:], proc(a, b: Workflow) -> bool {return a.id < b.id})
	info.workflows = workflows[:]
	return info, ""
}

@(private)
admit_directory :: proc(w: ^Work, path, kind, reference: string) -> (c: Candidate, err: string) {
	if w.services.snapshot != nil {
		taken, refused := w.services.snapshot(w.services.ctx, path)
		if refused != "" {return c, refused}
		if !complete(w) {return c, OUT_OF_MEMORY}
		if taken.name == "" || taken.version == "" || taken.digest == "" || len(taken.workflows) == 0 {return c, UNREADABLE_VALIDATION}
		c.info = {taken.name, taken.version, taken.dependencies, taken.requirements, taken.workflows}
		c.digest, c.tree = taken.digest, path
		c.source_kind, c.reference = kind, reference
		return c, ""
	}
	validated, refused := w.services.validate(w.services.ctx, path)
	if refused != "" {return c, refused}
	info, problem := read_tree(path)
	if problem != "" {return c, problem}
	c.info = info
	if c.name != validated.name || c.version != validated.version {return c, "package changed while reading"}
	c.digest, c.tree = validated.digest, path
	c.source_kind, c.reference = kind, reference
	return c, ""
}

@(private)
new_stage :: proc(w: ^Work) -> (string, bool) {
	// Room for the registration exists before the folder does.
	if reserve(&w.stages, len(w.stages) + 1) != nil {return "", false}
	temporary := string(posix.getenv("TMPDIR"))
	if temporary == "" {temporary = "/tmp"}
	buf: [posix.PATH_MAX]u8
	b: Path_Buffer
	if posix.realpath(cstr(temporary, &b), raw_data(buf[:])) == nil {return "", false}
	pattern := join(string(cstring(raw_data(buf[:]))), "noko-package.XXXXXXXX")
	if pattern == "" {return "", false}
	buffer, failed := make([]u8, len(pattern) + 1)
	if failed != nil {return "", false}
	copy(buffer, pattern)
	// The pattern has the length of the name it becomes.
	if !expect_residual(w, pattern) {return "", false}
	if posix.mkdtemp(raw_data(buffer)) == nil {return "", false}
	stage := string(buffer[:len(pattern)])
	if !expect_residual(w, stage) {return "", false}
	m: Meta
	found := Stat_Result.Failed
	if proceed(w, .Created, 0) {m, found = path_kind(stage)}
	if found != .Found || !is_dir(m) {
		keep_residual(w)
		return "", false
	}
	append(&w.stages, Stage{path = stage, id = m.id})
	return stage, true
}

@(private)
Archive_File :: struct {
	fd: i32,
}

@(private)
archive_read :: proc(data: rawptr, offset: u64, into: []u8) -> bool {
	file := (^Archive_File)(data)
	done := 0
	for done < len(into) {
		rest := len(into) - done
		n := posix.pread(posix.FD(file.fd), raw_data(into[done:]), uint(rest), posix.off_t(offset + u64(done)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

@(private)
archive_write :: proc(data: rawptr, chunk: []u8) -> bool {
	return write_all((^Archive_File)(data).fd, chunk)
}

// Creates the folder name below root with its parents. An existing folder is fine.
@(private)
make_directory :: proc(root, name: string) -> bool {
	dir, found := open_dir(join(root, name), true)
	if found != .Found {return false}
	close_fd(dir)
	return true
}

// Creates the parents and a new private file below root. -1 on failure, also
// when the file already exists.
@(private)
open_output :: proc(root, name: string, executable: bool) -> i32 {
	parent, leaf := parent_of(join(root, name))
	dir, found := open_dir(parent, true)
	if found != .Found {return -1}
	defer close_fd(dir)
	mode: u16 = 0o700 if executable else 0o600
	b: Path_Buffer
	return i32(posix.openat(posix.FD(dir), cstr(leaf, &b), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, private_mode(mode)))
}

@(private)
extract_entry :: proc(root: string, source: zip.Source, e: zip.Entry) -> bool {
	if e.directory {return make_directory(root, e.name)}
	fd := open_output(root, e.name, e.mode & 0o100 != 0)
	if fd < 0 {return false}
	defer close_fd(fd)
	output := Archive_File{fd}
	return zip.extract(source, e, {&output, archive_write})
}

// Extract into private staging and admit the package root it holds.
@(private)
admit_archive :: proc(w: ^Work, path, kind, reference: string, expected_wire := "", record_wire := false) -> (c: Candidate, err: string) {
	b: Path_Buffer
	fd := i32(posix.open(cstr(path, &b), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return c, "cannot open package archive"}
	s, good := release_file_meta(fd)
	if !good || !is_reg(s) {
		close_fd(fd)
		return c, "cannot open package archive"
	}
	candidate, problem := admit_archive_source(w, fd, s, kind, reference, expected_wire, record_wire)
	if posix.close(posix.FD(fd)) != .OK {return c, "cannot close package archive"}
	return candidate, problem
}

@(private)
admit_archive_source :: proc(w: ^Work, fd: i32, before: Meta, kind, reference, expected_wire: string, record_wire: bool) -> (Candidate, string) {
	if !record_wire {return admit_archive_fd(w, fd, before.size, kind, reference)}
	source := Archive_File{fd}
	wire := hash_archive(&source, before.size, {})
	if wire == "" || (expected_wire != "" && wire != expected_wire) {return {}, "package archive digest mismatch"}
	c, problem := admit_archive_fd(w, fd, before.size, kind, reference)
	if problem != "" {return {}, problem}
	after, good := release_file_meta(fd)
	if !good || after != before || hash_archive(&source, after.size, {}) != wire {
		return {}, "package archive changed during admission"
	}
	c.archive_digest = wire
	return c, ""
}

@(private)
admit_archive_fd :: proc(w: ^Work, fd: i32, size: u64, kind, reference: string) -> (c: Candidate, err: string) {
	bad := "invalid package archive"
	file := Archive_File{fd}
	source := zip.Source{&file, archive_read, size}
	entries, parsed := zip.read_entries(source, ENTRY_LIMIT)
	if !parsed {return c, bad}
	// Before staging: what package validate refuses is refused here too.
	admitted := zip.preflight(entries[:], {FILE_LIMIT, TOTAL_LIMIT, DEPTH_LIMIT}, zip.compose_nfc)
	if admitted != .Admitted {return c, zip.preflight_text(admitted)}
	stage, made := new_stage(w)
	if !made {return c, "cannot create package staging"}
	for e in entries {
		if !extract_entry(stage, source, e) {return c, bad}
	}
	root := stage
	if _, problem := read_manifest(stage); problem == "missing manifest" {
		dir, found := open_dir(stage)
		if found != .Found {return c, bad}
		defer close_fd(dir)
		names, listed := list_dir(dir)
		if !listed {return c, bad}
		wrappers := 0
		for name in names {
			if name == "__MACOSX" {continue}
			m, state := stat_at(dir, name)
			if state != .Found || !is_dir(m) {continue}
			wrappers += 1
			root = join(stage, name)
		}
		if wrappers != 1 {return c, "ambiguous package root"}
	}
	return admit_directory(w, root, kind, reference)
}

@(private)
remote_source :: proc(typed: string) -> bool {
	return strings.contains(typed, "://") || strings.has_prefix(typed, "git@")
}

@(private)
path_kind :: proc(path: string) -> (Meta, Stat_Result) {
	parent, leaf := parent_of(path)
	dir, found := open_dir(parent)
	if found != .Found {return {}, found}
	defer close_fd(dir)
	return stat_at(dir, leaf)
}

// A directory is a source package and a regular .nokopkg file an archive.
@(private)
admit_path :: proc(w: ^Work, path: string) -> (c: Candidate, err: string) {
	m, found := path_kind(path)
	if found == .Found && is_dir(m) {return admit_directory(w, path, KIND_SOURCE, path)}
	if found == .Found && is_reg(m) && strings.has_suffix(path, ARCHIVE_SUFFIX) {return admit_archive(w, path, KIND_ARCHIVE, path)}
	return c, strings.concatenate({"package path not found: ", path})
}

@(private)
Registry_Root :: struct {
	id, path: string,
}

// Configured registry rows of one scope. A missing file means no rows.
@(private)
registry_rows :: proc(config_root: string, authorized := false, evidence: ^Release_Evidence = nil) -> ([]reg.Row, string) {
	for directory in ([]string{".noko/workflow-packages", ".riela/workflow-packages"}) {
		path := join(join(config_root, directory), "registries.json")
		data: []byte
		result: Stat_Result
		if authorized {
			sample := release_sample(path, true)
			data, result = sample.bytes, sample.state
			if problem := remember_release(evidence, sample); problem != "" {return nil, problem}
		} else {
			data, result = read_path(path)
		}
		if result == .Absent {continue}
		if result != .Found {return nil, "unreadable registry config"}
		root, ok := parse_document(data)
		list, is_list := root["registries"].(json.Array)
		if !ok || !is_list {return nil, "invalid registry config"}
		rows := make([dynamic]reg.Row)
		for item in list {
			o, is_object := item.(json.Object)
			if !is_object {return nil, "invalid registry config"}
			row := reg.Row{id = text_member(o, "id"), url = text_member(o, "url"), branch = text_member(o, "defaultBranch")}
			if authorized {
				for key in ([]string{"id", "url", "defaultBranch", "localPath", "registeredAt", "updatedAt"}) {
					value, has := o[key]
					if !has {continue}
					if _, text := value.(json.String); !text {
						if _, null := value.(json.Null); !null {return nil, "invalid registry config"}
					}
				}
				if branch, has := o["defaultBranch"].(json.String); has && branch == "" {
					return nil, "invalid registry branch"
				}
			}
			if row.branch == "" {row.branch = reg.DEFAULT_BRANCH}
			row.local = text_member(o, "localPath")
			row.has_local = row.local != ""
			if authorized {
				if _, _, valid := reg.repository(row); !valid {return nil, "invalid registry config"}
			}
			if _, err := append(&rows, row); err != nil {return nil, OUT_OF_MEMORY}
		}
		if problem := reg.problem(rows[:]); problem != "" {return nil, problem}
		return rows[:], ""
	}
	return nil, ""
}

@(private)
registry_roots :: proc(w: ^Work, o: Options, config_root: string) -> ([]Registry_Root, string) {
	roots := make([dynamic]Registry_Root)
	if o.local_path != "" {
		append(&roots, Registry_Root{o.registry, lexical(w.env.cwd, o.local_path)})
		return roots[:], ""
	}
	all, problem := registry_rows(config_root)
	if problem != "" {return nil, problem}
	rows := reg.filter(all, o.registry, o.registry != "", o.registry_url, o.registry_url != "")
	if len(rows) == 0 && (o.registry != "" || o.registry_url != "") {
		return nil, "package registry not found offline"
	}
	for row in rows {
		if row.has_local {append(&roots, Registry_Root{row.id, lexical(config_root, row.local)})}
		append(&roots, Registry_Root{row.id, strings.concatenate({config_root, "-packages"})})
		if w.env.home != "" {
			append(&roots, Registry_Root{row.id, lexical(w.env.home, join(".noko/registries", row.id))})
		}
	}
	return roots[:], ""
}

// Where a discovered candidate was listed. record borrows the parsed index.
@(private)
Index_Selection :: struct {
	root, directory: string,
	record:          json.Object,
}

// The kind of an index record or manifest as package search reports it.
@(private)
offer_kind :: proc(o: json.Object) -> (kind: string, ok: bool) {
	value, has := o["kind"]
	if !has {return "workflow", true}
	text, is_text := value.(json.String)
	if !is_text {return "", false}
	switch text {
	case "workflow", "plugin", "combined": return text, true
	case "node-addon": return "plugin", true
	}
	return "", false
}

// The first local index record with this name. found is false when none has it.
@(private)
discover :: proc(w: ^Work, roots: []Registry_Root, name: string, selected: ^Index_Selection = nil) -> (c: Candidate, found: bool, err: string) {
	for root in roots {
		data, result := read_path(join(root.path, "registry-index.json"))
		if result == .Absent {continue}
		if result != .Found {return c, false, "unsupported registry root"}
		index, ok := parse_document(data)
		list, is_list := index["packages"].(json.Array)
		if !ok || !is_list {return c, false, "invalid registry index"}
		for item in list {
			record, is_object := item.(json.Object)
			if !is_object {return c, false, "invalid registry index record"}
			if text_member(record, "name") != name {continue}
			directory := text_member(record, "directory")
			if !view.safe_relative(directory, true) {return c, false, "invalid registry index record"}
			path := root.path if directory == "." else join(root.path, directory)
			admitted, refused := admit_directory(w, path, KIND_REGISTRY, path)
			if refused != "" {return c, false, refused}
			if admitted.name != name {return c, false, "registry record does not match its package"}
			admitted.registry = root.id
			if selected != nil {selected^ = {root.path, directory, record}}
			return admitted, true, ""
		}
	}
	return c, false, ""
}

// The snapshot file of source at revision, "" for the newest commit of its
// branch. A pinned commit is downloaded once per command. Every path and cache
// slot exists before the service is called: a lost one makes no effect and
// returns no path.
@(private)
github_archive :: proc(w: ^Work, source: reg.Github_Source, revision: string) -> (path, err: string) {
	if !complete(w) {return "", OUT_OF_MEMORY}
	if revision != "" {
		for f in w.fetched {
			if f.owner == source.owner && f.repository == source.repository && f.revision == revision {return f.path, ""}
		}
	}
	stage, made := new_stage(w)
	if !made {return "", "cannot create package staging"}
	target := join(stage, "source.zip")
	if target == "" || !complete(w) {return "", OUT_OF_MEMORY}
	if revision != "" && len(w.fetched) == cap(w.fetched) {
		if reserve(&w.fetched, max(4, 2 * cap(w.fetched))) != nil {return "", OUT_OF_MEMORY}
	}
	problem: string
	if w.services.github_download != nil {
		done := w.services.github_download(w.services.ctx, source, revision, target)
		if done.published {
			// The stage was made by the last new_stage. Removing it could remove
			// what now holds the name, so it is kept and reported.
			w.stages[len(w.stages) - 1].retained = true
			if expect_residual(w, stage) {keep_residual(w)}
			w.recovery = true
			return "", done.problem if done.problem != "" else GITHUB_FAILED
		}
		problem = done.problem
	} else {
		problem = w.services.github(w.services.ctx, source, revision, target)
	}
	if problem != "" {return "", problem}
	if !complete(w) {return "", OUT_OF_MEMORY}
	if revision != "" {
		// lifetime: the strings live in the arena of run, like w itself.
		added, failed := append(&w.fetched, Fetched{source.owner, source.repository, revision, target})
		if added != 1 || failed != nil {return "", OUT_OF_MEMORY}
	}
	return target, ""
}

// Extracts the package folder of one snapshot and admits it. The commit is the
// one the snapshot names; the caller compares it with a locked one.
@(private)
admit_github :: proc(w: ^Work, source: reg.Github_Source, revision: string) -> (c: Candidate, err: string) {
	bad := "invalid GitHub archive"
	unsafe_directory := "unsafe or missing package directory"
	if w.services.github == nil && w.services.github_download == nil {return c, "GitHub package sources are not available"}
	path, problem := github_archive(w, source, revision)
	if problem != "" {return c, problem}
	b: Path_Buffer
	if !proceed(w, .Archive_Open) {return c, bad}
	fd := i32(posix.open(cstr(path, &b), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return c, bad}
	defer close_fd(fd)
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK || !is_reg(meta_of(s)) {return c, bad}
	file := Archive_File{fd}
	snapshot := zip.Source{&file, archive_read, meta_of(s).size}
	archive, status := zip.read_git_archive(snapshot, source.path, ENTRY_LIMIT, context.allocator, runtime.heap_allocator())
	#partial switch status {
	case .Ok:
	case .Unsafe: return c, unsafe_directory
	case .Too_Large: return c, "package is too large"
	case: return c, bad
	}
	if len(archive.entries) == 0 {return c, unsafe_directory}
	stage, made := new_stage(w)
	if !made {return c, "cannot create package staging"}
	tree := join(stage, "tree")
	if !make_directory(stage, "tree") {return c, "cannot create package staging"}
	total: u64
	if !proceed(w, .Archive_Extract) {return c, bad}
	for e in archive.entries {
		if !view.safe_inventory_path(e.name) || strings.count(e.name, "/") >= DEPTH_LIMIT {return c, unsafe_directory}
		if e.size > FILE_LIMIT || TOTAL_LIMIT - total < e.size {return c, "package is too large"}
		total += e.size
		if e.directory {
			if !make_directory(tree, e.name) {return c, bad}
			continue
		}
		target := open_output(tree, e.name, e.executable)
		if target < 0 {return c, bad}
		output := Archive_File{target}
		written := zip.extract_git(snapshot, e, {&output, archive_write})
		close_fd(target)
		if !written {return c, bad}
	}
	c, err = admit_directory(w, tree, KIND_GITHUB, reg.github_reference(source))
	c.revision, c.branch = archive.revision, source.branch
	return c, err
}
