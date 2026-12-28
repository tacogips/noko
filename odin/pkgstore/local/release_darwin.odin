#+build darwin
package pkgstore_local

import "core:crypto/sha2"
import "core:encoding/json"
import "core:strings"
import "core:sys/posix"
import "core:time"
import reg "../../pkgregistry"
import view "../../pkgview"

@(private)
Release_Sample :: struct {
	path: string,
	state: Stat_Result,
	parent: Identity,
	meta: Meta,
	bytes: []byte,
	content: bool,
}

@(private)
Release_Evidence :: struct {
	generation: u64,
	samples: [dynamic]Release_Sample,
}

@(private)
release_file_meta :: proc(fd: i32) -> (Meta, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return meta_of(s), true
}

// Keep both the configured path identity and the exact bytes read from its
// pinned parent. A missing parent differs from a missing leaf in a live parent.
@(private)
release_sample :: proc(path: string, content: bool) -> Release_Sample {
	sample := Release_Sample{path = path, content = content, state = .Failed}
	if path == "" {return sample}
	parent, leaf := parent_of(path)
	fd, state := open_dir(parent)
	sample.state = state
	if state != .Found {return sample}
	defer close_fd(fd)
	m, ok := release_file_meta(fd)
	if !ok {
		sample.state = .Failed
		return sample
	}
	sample.parent = m.id
	sample.meta, sample.state = stat_at(fd, leaf)
	if !content || sample.state != .Found {return sample}
	if !is_reg(sample.meta) || sample.meta.links != 1 {
		sample.state = .Failed
		return sample
	}
	sample.bytes, sample.state = read_at(fd, leaf)
	after, present := stat_at(fd, leaf)
	if present != .Found || sample.state != .Found || after != sample.meta {sample.state = .Failed}
	return sample
}

@(private)
same_release_sample :: proc(a, b: Release_Sample) -> bool {
	return a.path == b.path && a.state == b.state && a.parent == b.parent &&
	       a.meta == b.meta && string(a.bytes) == string(b.bytes)
}

@(private)
remember_release :: proc(evidence: ^Release_Evidence, sample: Release_Sample) -> string {
	if sample.state == .Failed {return "unsafe registry evidence"}
	for old in evidence.samples {
		if old.path != sample.path || old.content != sample.content {continue}
		return "" if same_release_sample(old, sample) else "registry release evidence changed"
	}
	if _, err := append(&evidence.samples, sample); err != nil {return OUT_OF_MEMORY}
	return ""
}

@(private)
release_current :: proc(w: ^Work) -> string {
	if w.release.generation == 0 {return ""}
	if reg.stopped(w.services.registry) {return "registry acquisition cancelled"}
	for sample in w.release.samples {
		if !same_release_sample(sample, release_sample(sample.path, sample.content)) {
			return "registry release evidence changed"
		}
	}
	return "" if complete(w) else OUT_OF_MEMORY
}

@(private)
begin_release :: proc(w: ^Work) -> bool {
	if w.services.registry.fetch == nil || reg.stopped(w.services.registry) {return false}
	w.release.generation = u64(time.tick_now()._nsec)
	return w.release.generation != 0
}

@(private)
release_roots :: proc(w: ^Work, paths: Paths, id: string) -> (reg.Row, []Registry_Root, string) {
	root := config_root(w.env, paths.scope)
	rows, trouble := registry_rows(root, true, &w.release)
	if trouble != "" {return {}, nil, trouble}
	selected, found := reg.configured(rows, id)
	if !found || !complete(w) {return {}, nil, "package registry not configured"}
	// At most three distinct paths in local, sibling, cache order.
	// The caller's command arena owns the short list.
	locations := [3]string{
		lexical(root, selected.local) if selected.has_local else "",
		strings.concatenate({root, "-packages"}),
		join(w.env.home, join(".noko/registries", id)) if w.env.home != "" else "",
	}
	list, failed := make([]Registry_Root, len(locations))
	if failed != nil || !complete(w) {return {}, nil, OUT_OF_MEMORY}
	count := 0
	location: for path in locations {
		if path == "" {continue}
		for prior in list[:count] {
			if prior.path == path {continue location}
		}
		list[count] = {id, path}
		count += 1
	}
	return selected, list[:count], ""
}

@(private)
authorized_dependencies :: proc(candidate: Candidate, row: reg.Row, replay := false) -> bool {
	for dependency in candidate.requirements {
		if (dependency.kind != "" && dependency.kind != ADMITTED_KIND) ||
		   (dependency.registry != "" && dependency.registry != row.id) ||
		   (!replay && dependency.branch != "" && dependency.branch != row.branch) {return false}
	}
	return true
}

@(private)
locked_dependency_agrees :: proc(candidate: Candidate, lock: Lockfile) -> bool {
	for dependency in candidate.requirements {
		if dependency.registry == "" {continue}
		entry, installed := find_entry(lock, dependency.name)
		if installed && entry.registry != dependency.registry {return false}
	}
	return true
}

@(private)
release_discover :: proc(w: ^Work, paths: Paths, id, name: string) -> (Candidate, bool, string) {
	row, roots, problem := release_roots(w, paths, id)
	if problem != "" {return {}, false, problem}
	for root in roots {
		sample := release_sample(join(root.path, "registry-index.json"), true)
		if err := remember_release(&w.release, sample); err != "" {return {}, false, err}
		if sample.state == .Absent {continue}
		doc, valid := parse_document(sample.bytes)
		items, listed := doc["packages"].(json.Array)
		if !valid || !listed || len(items) > ENTRY_LIMIT {return {}, false, "invalid registry index"}
		if identity, present := doc["registry"]; present {
			if _, null := identity.(json.Null); !null {
				o, object := identity.(json.Object)
				if !object || text_member(o, "id") != id {return {}, false, "registry index identity mismatch"}
			}
		}
		record: json.Object
		for item in items {
			value, ok := item.(json.Object)
			if !ok {return {}, false, "invalid registry index record"}
			if text_member(value, "name") != name {continue}
			if record != nil {return {}, false, "ambiguous registry release"}
			record = value
		}
		if record == nil {continue}
		directory := text_member(record, "directory")
		kind, good := offer_kind(record)
		if !good || kind != ADMITTED_KIND || !view.safe_relative(directory, true) {
			return {}, false, "invalid registry release record"
		}
		path := root.path if directory == "." else join(root.path, directory)
		location := release_sample(path, false)
		if err := remember_release(&w.release, location); err != "" {return {}, false, err}
		if location.state == .Found {
			if !is_dir(location.meta) {return {}, false, "unsafe registry package directory"}
			candidate, refused := admit_directory(w, path, KIND_REGISTRY, path)
			if refused != "" {return {}, false, refused}
			if candidate.name != name {return {}, false, "registry record does not match its package"}
			candidate.registry = id
			if !authorized_dependencies(candidate, row) {return {}, false, "dependency is outside the registry grant"}
			return candidate, true, ""
		}
		request := reg.release_request(row, name, text_member(record, "version"), text_member(record, "archiveURL"),
		                               text_member(record, "archiveSHA256"), w.release.generation)
		if request.purpose != .Release {return {}, false, "invalid registry archive offer"}
		candidate, refused := acquire_release(w, request)
		if refused == "" && !authorized_dependencies(candidate, row) {
			return {}, false, "dependency is outside the registry grant"
		}
		return candidate, refused == "", refused
	}
	return {}, false, ""
}

@(private)
Release_File :: struct {
	fd: i32,
	written: u64,
	service: reg.Service,
}

@(private)
receive_release :: proc(ctx: rawptr, bytes: []byte) -> bool {
	stage := (^Release_File)(ctx)
	if reg.stopped(stage.service) || u64(len(bytes)) > reg.RELEASE_LIMIT - stage.written {return false}
	offset := 0
	for offset < len(bytes) {
		left := len(bytes) - offset
		n := posix.write(posix.FD(stage.fd), raw_data(bytes[offset:]), uint(left))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		offset += int(n)
	}
	stage.written += u64(len(bytes))
	return true
}

@(private)
hash_archive :: proc(file: ^Archive_File, size: u64, service: reg.Service) -> string {
	if size > reg.RELEASE_LIMIT {return ""}
	hasher: sha2.Context_256
	sha2.init_256(&hasher)
	block: [64 * 1024]byte
	offset: u64
	for offset < size {
		if reg.stopped(service) {return ""}
		n := int(min(u64(len(block)), size - offset))
		if !archive_read(file, offset, block[:n]) {return ""}
		sha2.update(&hasher, block[:n])
		offset += u64(n)
	}
	digest: [32]byte
	sha2.final(&hasher, digest[:])
	return view.hex_text(digest[:], "sha256:")
}

@(private)
admit_release_fd :: proc(w: ^Work, fd: i32, request: reg.Acquisition) -> (Candidate, string) {
	file := Release_File{fd = fd, service = w.services.registry}
	if err := w.services.registry.fetch(w.services.registry.ctx, request, {receive_release, &file}); err != "" {return {}, err}
	if posix.fsync(posix.FD(fd)) != .OK {return {}, "cannot flush registry archive"}
	meta, good := release_file_meta(fd)
	if !good || !is_reg(meta) || meta.links != 1 || meta.size != file.written || !complete(w) {
		return {}, "invalid registry archive stage"
	}
	source := Archive_File{fd}
	wire_pin := hash_archive(&source, meta.size, file.service)
	if !reg.raw_pin_matches(request.digest, wire_pin) {return {}, "registry archive digest mismatch"}
	c, problem := admit_archive_fd(w, fd, meta.size, KIND_REGISTRY, request.url)
	if problem != "" {return {}, problem}
	after, unchanged := release_file_meta(fd)
	if !unchanged || meta != after || hash_archive(&source, meta.size, file.service) != wire_pin {
		return {}, "registry archive changed during admission"
	}
	if c.name != request.name || c.version != request.version {return {}, "registry archive manifest mismatch"}
	c.archive_digest, c.registry = wire_pin, request.row.id
	return c, release_current(w)
}

@(private)
acquire_release :: proc(w: ^Work, request: reg.Acquisition) -> (Candidate, string) {
	if request.purpose != .Release || request.generation == 0 || request.generation != w.release.generation ||
	   !complete(w) || w.services.registry.fetch == nil {return {}, "registry release requires authorization"}
	if problem := release_current(w); problem != "" {return {}, problem}
	stage, made := new_stage(w)
	if !made {return {}, "cannot stage registry archive"}
	dir, found := open_dir(stage)
	if found != .Found {return {}, "cannot open registry archive stage"}
	defer close_fd(dir)
	fd := i32(posix.openat(posix.FD(dir), "release.nokopkg",
		{.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, private_mode(0o600)))
	if fd < 0 {return {}, "cannot create registry archive stage"}
	candidate, problem := admit_release_fd(w, fd, request)
	if posix.close(posix.FD(fd)) != .OK {return {}, "cannot close registry archive"}
	return candidate, problem
}
