#+build darwin
// One package directory snapshot: manifest, inventory, digest and definitions.
package pkgcli

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import view "../pkgview"

@(private)
MANIFEST_LIMIT :: 16 * 1024 * 1024
@(private)
FILE_LIMIT :: u64(1) << 30
@(private)
TOTAL_LIMIT :: u64(4) << 30
@(private)
ENTRY_LIMIT :: 100_000
@(private)
DEPTH_LIMIT :: 128

@(private)
Entry :: struct {
	raw, path: string, // on-disk relative path and NFC path
	meta:      Meta,
}

@(private)
Definition :: struct {
	id, path: string,
	value:    Value,
	bytes:    []u8, // exactly the content the package digest was computed over
}

// The content of one selected definition, taken while it was framed.
@(private)
Framed :: struct {
	found: bool,
	bytes: []u8,
}

@(private)
definition_path :: proc(dir: string) -> string {
	return "workflow.json" if dir == "" else strings.concatenate({dir, "/workflow.json"})
}

@(private)
Package :: struct {
	manifest:    Manifest,
	digest:      string,
	definitions: []Definition,
	identity:    Meta,
	inventory:   string, // names, identities, sizes and times of every entry
}

@(private)
Walk :: struct {
	files:   [dynamic]Entry,
	seen:    map[string]bool,
	stamp:   strings.Builder,
	visited: int,
	total:   u64,
}

@(private)
walk :: proc(w: ^Walk, fd: i32, prefix: string, depth: int, excluded: bool) -> string {
	if depth > DEPTH_LIMIT {return "package tree is too deep"}
	names, ok := list_dir(fd)
	if !ok {return "cannot read package directory"}
	for name in names {
		w.visited += 1
		if w.visited > ENTRY_LIMIT {return "package has too many entries"}
		rel := name
		if prefix != "" {
			full, failed := strings.concatenate({prefix, "/", name})
			if failed != nil {return "out of memory"}
			rel = full
		}
		if !view.safe_inventory_path(rel) {return "unsafe package path"}
		path, normal := nfc(rel)
		if !normal || !view.safe_inventory_path(path) {return "unsupported package path encoding"}
		m, found := stat_at(fd, name)
		if found != .Found {return "package changed while reading"}
		skip := excluded || view.ignored_name(name)
		// A short line would let two different inventories compare equal.
		line := fmt.aprintf("%q %d %d %d %d %d %d\n", rel, m.ino, m.mode, m.size, m.mtime, m.mtime_ns, m.links)
		if !strings.has_suffix(line, "\n") || strings.write_string(&w.stamp, line) != len(line) {return "out of memory"}
		if is_dir(m) {
			child := open_dir_at(fd, name)
			if child < 0 {return "package changed while reading"}
			e := walk(w, child, rel, depth + 1, skip)
			close_fd(child)
			if e != "" {return e}
		} else if is_reg(m) {
			if skip {continue}
			if path in w.seen {return "duplicate normalized package path"}
			w.seen[path] = true
			if path not_in w.seen {return "out of memory"}
			if m.size > FILE_LIMIT || TOTAL_LIMIT - w.total < m.size {return "package is too large"}
			w.total += m.size
			if _, failed := append(&w.files, Entry{rel, path, m}); failed != nil {return "out of memory"}
		} else {
			return "unsupported package entry"
		}
	}
	return ""
}

// Open the parent of a relative path below root, following no link.
@(private)
open_parent :: proc(root: i32, rel: string) -> (dir: i32, name: string) {
	dir = open_dir_at(root, ".")
	name = rel
	for dir >= 0 {
		slash := strings.index_byte(name, '/')
		if slash < 0 {break}
		next := open_dir_at(dir, name[:slash])
		close_fd(dir)
		dir = next
		name = name[slash + 1:]
	}
	return
}

@(private)
frame_stream :: proc(f: ^view.Framer, root: i32, e: Entry, keep: []u8 = nil) -> bool {
	dir, name := open_parent(root, e.raw)
	if dir < 0 {return false}
	defer close_fd(dir)
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return false}
	defer close_fd(fd)
	m, ok := fd_meta(fd)
	if !ok || m != e.meta {return false}
	view.frame_file(f, e.path, e.meta.mode & 0o100 != 0, e.meta.size)
	chunk: [32 * 1024]u8
	left := e.meta.size
	for left > 0 {
		want := int(min(left, u64(len(chunk))))
		n := posix.read(posix.FD(fd), raw_data(chunk[:]), uint(want))
		if n <= 0 {return false}
		view.frame_content(f, chunk[:n])
		if keep != nil {copy(keep[e.meta.size - left:], chunk[:n])}
		left -= u64(n)
	}
	after, aok := fd_meta(fd)
	return aok && after == e.meta
}

@(private)
definitions :: proc(m: Manifest, framed: []Framed) -> ([]Definition, string) {
	out := make([dynamic]Definition)
	for dir, i in m.selections {
		rel := definition_path(dir)
		// A definition outside the framed files is not covered by the digest.
		if !framed[i].found {return nil, fmt.aprintf("missing workflow definition: %s", rel)}
		data := framed[i].bytes
		v, ok := parse_json(data)
		if !ok {return nil, fmt.aprintf("malformed workflow definition: %s", rel)}
		id := text_of(v, "id")
		nodes, has := get(v, "nodes")
		if !view.valid_workflow_id(id) || !has || nodes.kind != .Array {
			return nil, fmt.aprintf("unsupported workflow definition: %s", rel)
		}
		for d in out {
			if d.id == id {return nil, fmt.aprintf("duplicate workflow id: %s", id)}
		}
		if _, failed := append(&out, Definition{id, dir, v, data}); failed != nil {return nil, "out of memory"}
	}
	slice.sort_by(out[:], proc(a, b: Definition) -> bool {return a.id < b.id})
	return out[:], ""
}

// staged replaces the manifest bytes so init can compute the final digest
// before publication.
@(private)
inspect :: proc(root: i32, staged: []u8 = nil, after_framing: proc(root: i32) = nil) -> (p: Package, err: string) {
	identity, ok := fd_meta(root)
	if !ok {return p, "cannot read package directory"}
	p.identity = identity
	noko_data, _, noko := read_at(root, "noko-package.json", MANIFEST_LIMIT)
	riela_data, _, riela := read_at(root, "riela-package.json", MANIFEST_LIMIT)
	if noko == .Failed || riela == .Failed {return p, invalid("unreadable or oversized manifest")}
	if _, plugin := stat_at(root, "noko-plugin.toml"); plugin != .Absent {return p, "unsupported combined package: noko-plugin.toml"}
	data: []u8
	if staged != nil {
		data = staged
	} else {
		if noko == .Found && riela == .Found {return p, "DUPLICATE_MANIFEST"}
		if noko == .Absent && riela == .Absent {return p, "missing manifest"}
		data = noko_data if noko == .Found else riela_data
	}
	p.manifest, err = decode_manifest(data)
	if err != "" {return}

	w := Walk{stamp = strings.builder_make()}
	if e := walk(&w, root, "", 0, false); e != "" {return p, e}
	framed := make([dynamic]Entry)
	for f in w.files {
		if f.raw == "noko-package.json" || f.raw == "riela-package.json" {continue}
		if _, failed := append(&framed, f); failed != nil {return p, "out of memory"}
	}
	slice.sort_by(framed[:], proc(a, b: Entry) -> bool {return a.path < b.path})
	selected := make(map[string]int)
	contents, contents_failed := make([]Framed, len(p.manifest.selections))
	if contents_failed != nil {return p, "out of memory"}
	for dir, i in p.manifest.selections {
		path, normal := nfc(definition_path(dir))
		if !normal {return p, "unsupported package path encoding"}
		selected[path] = i
		if path not_in selected {return p, "out of memory"}
	}
	if len(selected) != len(p.manifest.selections) {return p, "duplicate workflow definition selection"}
	f: view.Framer
	view.frame_begin(&f, p.manifest.meta, u64(len(framed)))
	for e in framed {
		keep: []u8
		if i, wanted := selected[e.path]; wanted {
			if e.meta.size > MANIFEST_LIMIT {return p, fmt.aprintf("missing workflow definition: %s", e.path)}
			held, failed := make([]u8, int(e.meta.size))
			if failed != nil {return p, "out of memory"}
			contents[i] = {true, held}
			keep = held
		}
		if !frame_stream(&f, root, e, keep) {return p, "package changed while reading"}
	}
	p.digest = view.frame_finish(&f)
	if after_framing != nil {after_framing(root)}
	p.definitions, err = definitions(p.manifest, contents)
	p.inventory = strings.to_string(w.stamp)
	return
}

// Full validation of one directory, checked twice against concurrent change.
@(private)
validate_package :: proc(path: string) -> (p: Package, err: string) {
	fd, found := open_dir(path)
	if found != .Found {return p, "cannot open package directory"}
	defer close_fd(fd)
	p, err = inspect(fd)
	if err != "" {return}
	if p.digest != p.manifest.digest {return p, "package digest mismatch"}
	again_fd, again_found := open_dir(path)
	if again_found != .Found {return p, "package changed while reading"}
	defer close_fd(again_fd)
	again, problem := inspect(again_fd)
	if problem != "" {return p, problem}
	if again.identity.ino != p.identity.ino || again.inventory != p.inventory || again.digest != p.digest {
		return p, "package changed while reading"
	}
	return p, ""
}
