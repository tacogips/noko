#+build darwin
package pkgcli

import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:time"
import reg "../pkgregistry"
import view "../pkgview"

@(private)
REFRESH_INDEX :: "registry-index.json"

Refresh :: struct {
	arena: virtual.Arena,
	service: reg.Service,
	home, id: string,
	roots: []string,
	config: []string,
	dir, ticket, writer: i32,
	chain: [4]Meta,
	generation: u64,
	index: Meta,
	bytes: []byte,
	prior: Stat_Result,
	ready: bool,
}

refresh_close :: proc(r: ^Refresh) {
	if !r.ready {return}
	close_fd(r.writer)
	close_fd(r.ticket)
	close_fd(r.dir)
	virtual.arena_destroy(&r.arena)
	r^ = {}
}

@(private)
refresh_config :: proc(roots: []string, id: string, stamps: []string) -> (binding: reg.Row, problem: string) {
	for root, i in roots {
		evidence := strings.builder_make()
		rows, err := read_config(root, &evidence)
		if err != "" {return {}, err}
		for row in rows {
			if _, _, ok := reg.repository(row); !ok {return {}, "invalid registry configuration"}
		}
		row, found := reg.configured(rows, id)
		if !found {return {}, "package registry not configured"}
		if i > 0 {
			owner, repo, _ := reg.repository(binding)
			other_owner, other_repo, _ := reg.repository(row)
			if !view.equal_lower(owner, other_owner) || !view.equal_lower(repo, other_repo) || binding.branch != row.branch {
				return {}, "conflicting registry configuration"
			}
		}
		binding = row
		stamps[i] = strings.to_string(evidence)
	}
	return
}

@(private)
private_directory :: proc(m: Meta) -> bool {
	return is_dir(m) && m.uid == u32(posix.geteuid()) && m.mode & 0o077 == 0
}

@(private)
cache_directory :: proc(home, id: string, create: bool, chain: ^[4]Meta) -> (i32, bool) {
	cur, state := open_dir(home)
	if state != .Found {return -1, false}
	m, ok := fd_meta(cur)
	if !ok || !private_directory(m) {
		close_fd(cur)
		return -1, false
	}
	chain[0] = m
	for part, i in ([]string{".noko", "registries", id}) {
		next := open_dir_at(cur, part)
		if next < 0 && create && c_errno()^ == ENOENT {
			if posix.mkdirat(posix.FD(cur), cstr(part), transmute(posix.mode_t)u16(0o700)) == .OK {
				if posix.fsync(posix.FD(cur)) != .OK {
					close_fd(cur)
					return -1, false
				}
			}
			next = open_dir_at(cur, part)
		}
		close_fd(cur)
		m, ok = fd_meta(next)
		if !ok || !private_directory(m) {
			close_fd(next)
			return -1, false
		}
		chain[i+1] = m
		cur = next
	}
	return cur, true
}

@(private)
refresh_sample :: proc(dir: i32) -> ([]byte, Meta, Stat_Result) {
	data, m, state := read_at(dir, REFRESH_INDEX, reg.INDEX_LIMIT)
	if state == .Found && (m.links != 1 || m.uid != u32(posix.geteuid()) || m.mode & 0o022 != 0) {
		return nil, {}, .Failed
	}
	return data, m, state
}

@(private)
refresh_same :: proc(r: ^Refresh) -> bool {
	if reg.stopped(r.service) {return false}
	variants: [2]string
	_, err := refresh_config(r.roots, r.id, variants[:len(r.roots)])
	if err != "" {return false}
	for old, i in r.config {
		if old != variants[i] {return false}
	}
	chain: [4]Meta
	dir, ok := cache_directory(r.home, r.id, false, &chain)
	if !ok {return false}
	defer close_fd(dir)
	for old, i in r.chain {
		if chain[i].dev != old.dev || chain[i].ino != old.ino {return false}
	}
	active, active_state := stat_at(dir, ".refresh.lock")
	ticket, identified := fd_meta(r.ticket)
	locked := identified && active_state == .Found && active == ticket
	data, meta, state := refresh_sample(dir)
	unchanged := state == r.prior && meta == r.index && string(data) == string(r.bytes)
	return reg.current_generation(r.generation, r.generation if locked else 0, unchanged, reg.stopped(r.service))
}

// Compare the actual sample decoded by a consumer to the committed index.
// Bytes are borrowed for this comparison only.
refresh_matches :: proc(r: ^Refresh, directory_device, directory_inode, file_device, file_inode: u64, bytes: string) -> bool {
	return r.prior == .Found && refresh_directory_matches(r, directory_device, directory_inode) &&
	       r.index.dev == file_device && r.index.ino == file_inode && string(r.bytes) == bytes
}

refresh_directory_matches :: proc(r: ^Refresh, device, inode: u64) -> bool {
	return r.chain[3].dev == device && r.chain[3].ino == inode
}

@(private)
sample_refresh_cache :: proc(r: ^Refresh, dir: i32, meta: Meta, data: []byte, state: Stat_Result) -> bool {
	if state != .Found {return false}
	parent, ok := fd_meta(dir)
	return ok && refresh_matches(r, parent.dev, parent.ino, meta.dev, meta.ino, string(data))
}

// Check the committed generation after the normal offline consumer returns.
refresh_current :: proc(r: ^Refresh) -> bool {
	context.allocator = virtual.arena_allocator(&r.arena)
	context.temp_allocator = context.allocator
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	same := refresh_same(r)
	return same && !latch.failed
}

@(private)
Refresh_Body :: struct {
	data: [dynamic]byte,
	limit: int,
}

@(private)
collect_chunk :: proc(ctx: rawptr, bytes: []byte) -> bool {
	body := (^Refresh_Body)(ctx)
	if len(bytes) > body.limit - len(body.data) {return false}
	_, err := append(&body.data, ..bytes)
	return err == nil
}

@(private)
validate_refresh_index :: proc(row: reg.Row, bytes: []byte) -> string {
	doc, ok := parse_json(bytes)
	if !ok || doc.kind != .Object {return "invalid registry index"}
	if !index_header(doc) {return "invalid registry index header"}
	if identity, has := get(doc, "registry"); has && identity.kind != .Null {
		if text_of(identity, "id") != row.id {return "registry index identity mismatch"}
		if url := text_of(identity, "url"); url != "" {
			owner, repo, valid := reg.repository(reg.Row{id = row.id, url = url, branch = row.branch})
			want_owner, want_repo, _ := reg.repository(row)
			if !valid || !view.equal_lower(owner, want_owner) || !view.equal_lower(repo, want_repo) {
				return "registry index repository mismatch"
			}
		}
	}
	items, found := get(doc, "packages")
	if !found || items.kind != .Array || len(items.items) > 100_000 {return "invalid registry index"}
	seen: map[string]bool
	for x in items.items {
		record, good := index_record(row.id, x)
		if !good {return "invalid registry index record"}
		if _, valid := typed_row(x); !valid {return "invalid registry search record"}
		if ids, has := get(x, "workflowIds"); has {
			if ids.kind != .Array {return "invalid registry workflow IDs"}
			for id in ids.items {
				if id.kind != .String || !reg.workflow_id(id.s) {
					return "invalid registry workflow ID"
				}
			}
		}
		url, _ := get(x, "archiveURL")
		digest, _ := get(x, "archiveSHA256")
		archive := url.kind != .Null || digest.kind != .Null
		if archive && (url.kind != .String || digest.kind != .String ||
		   reg.release_request(row, record.name, text_of(x, "version"), url.s, digest.s, 1).purpose != .Release) {
			return "invalid registry archive offer"
		}
		existing, duplicate := seen[record.name]
		if duplicate && (archive || existing) {return "ambiguous registry archive offer"}
		if _, err := map_insert(&seen, record.name, archive); err != nil {return "out of memory"}
	}
	return ""
}

@(private)
remove_refresh_stage :: proc(dir: i32, name: string, stage: Meta) {
	now, state := stat_at(dir, name)
	if state == .Found && now.dev == stage.dev && now.ino == stage.ino {
		_ = posix.unlinkat(posix.FD(dir), cstr(name), {})
	}
}

@(private)
open_refresh_lock :: proc(dir: i32, name: cstring) -> i32 {
	fd := i32(posix.openat(posix.FD(dir), name,
		{.CREAT, .RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	m, identified := fd_meta(fd)
	if !identified || !is_reg(m) || m.uid != u32(posix.geteuid()) || m.links != 1 || m.mode & 0o077 != 0 ||
	   c_flock(fd, 2 | 4) != 0 {
		close_fd(fd)
		return -1
	}
	return fd
}

@(private)
index_checkpoint :: proc(r: ^Refresh, point: reg.Index_Cut) -> bool {
	probe := r.service.index_checkpoint
	return probe == nil || probe(r.service.ctx, point)
}

@(private)
publish_refresh :: proc(r: ^Refresh, data: []byte, generation: u64, latch: ^Latch) -> string {
	stage_name := fmt.aprintf(".registry-index-%d-%d", posix.getpid(), generation)
	if stage_name == "" || latch.failed {return "out of memory"}
	fd := i32(posix.openat(posix.FD(r.dir), cstr(stage_name),
		{.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return "cannot stage registry index"}
	stage, identified := fd_meta(fd)
	if !identified {
		close_fd(fd)
		return "cannot identify registry index stage"
	}
	defer remove_refresh_stage(r.dir, stage_name, stage)
	wrote := refresh_write(fd, data)
	synced := wrote && posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK && posix.fsync(posix.FD(fd)) == .OK
	closed := posix.close(posix.FD(fd)) == .OK
	if !synced || !closed {return "cannot save registry index stage"}
	if !index_checkpoint(r, .Before_Rename) {return "registry index publication interrupted"}
	when reg.ACQUISITION_MUTANT != "stale_index" {
		if !refresh_same(r) || latch.failed {return "registry evidence changed before publication"}
	}
	staged, named, present := read_at(r.dir, stage_name, reg.INDEX_LIMIT)
	if present != .Found || named.dev != stage.dev || named.ino != stage.ino || named.links != 1 ||
	   string(staged) != string(data) {
		return "registry index stage changed"
	}
	stage_path, index_path := cstr(stage_name), cstr(REFRESH_INDEX)
	if latch.failed || stage_path == nil || index_path == nil {return "out of memory"}
	if posix.renameat(posix.FD(r.dir), stage_path, posix.FD(r.dir), index_path) != .OK {
		return "cannot publish registry index"
	}
	if !index_checkpoint(r, .After_Rename) || !index_checkpoint(r, .Before_Sync) ||
	   posix.fsync(posix.FD(r.dir)) != .OK {return "registry index published with uncertain durability"}
	r.bytes, r.index, r.prior = refresh_sample(r.dir)
	if r.prior != .Found || r.index.dev != stage.dev || r.index.ino != stage.ino ||
	   string(r.bytes) != string(data) || latch.failed {return "registry index changed after publication"}
	return ""
}

@(private)
refresh_write :: proc(fd: i32, data: []byte) -> bool {
	offset := 0
	for offset < len(data) {
		left := len(data) - offset
		n := posix.write(posix.FD(fd), raw_data(data[offset:]), uint(left))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		offset += int(n)
	}
	return true
}

// roots and service are borrowed until refresh_close. Always call refresh_close
// after return, including refusal. Preflight returns a fixed diagnosis.
refresh_begin :: proc(r: ^Refresh, roots: []string, home, id: string, service: reg.Service,
                      limit: int = reg.INDEX_LIMIT, preflight: proc(id: string, data: []byte) -> string = nil) -> string {
	if service.fetch == nil || len(roots) == 0 || len(roots) > 2 || limit <= 0 || limit > reg.INDEX_LIMIT ||
	   !view.valid_registry_id(id) || home == "" {return "registry refresh requires an authorized configured ID"}
	if reg.stopped(service) {return "registry refresh cancelled"}
	if virtual.arena_init_growing(&r.arena) != nil {return "out of memory"}
	r.ready, r.dir, r.ticket, r.writer = true, -1, -1, -1
	context.allocator = virtual.arena_allocator(&r.arena)
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	stamps := make([]string, len(roots))
	if latch.failed {return "out of memory"}
	r.roots, r.home, r.id, r.config, r.service = roots, home, id, stamps, service
	binding, err := refresh_config(roots, id, stamps)
	if latch.failed {return "out of memory"}
	if err != "" {return "invalid or conflicting registry configuration"}
	generation := u64(time.tick_now()._nsec)
	if generation == 0 {return "cannot identify registry refresh"}
	request := reg.index_request(binding, generation, u64(limit))
	if request.purpose != .Index || latch.failed {return "cannot bind registry refresh"}
	ok: bool
	r.generation = generation
	r.dir, ok = cache_directory(home, id, true, &r.chain)
	if !ok {return "registry cache is not private"}
	r.ticket = open_refresh_lock(r.dir, ".refresh.lock")
	if r.ticket < 0 {return "registry refresh is busy or unsafe"}
	r.writer = open_refresh_lock(r.dir, ".refresh-write.lock")
	if r.writer < 0 {return "registry refresh writer is busy or unsafe"}
	r.bytes, r.index, r.prior = refresh_sample(r.dir)
	if r.prior == .Failed || !refresh_same(r) || latch.failed {return "registry cache evidence is unsafe"}
	closed := posix.close(posix.FD(r.writer)) == .OK
	r.writer = -1
	if !closed {return "cannot release registry writer lock"}
	body := Refresh_Body{data = make([dynamic]byte), limit = limit}
	if latch.failed {return "out of memory"}
	if trouble := service.fetch(service.ctx, request, {collect_chunk, &body}); trouble != "" {return trouble}
	if latch.failed {return "out of memory"}
	if index_problem := validate_refresh_index(binding, body.data[:]); index_problem != "" {return index_problem}
	if preflight != nil {
		if consumer_problem := preflight(id, body.data[:]); consumer_problem != "" {return consumer_problem}
	}
	if latch.failed {return "out of memory"}
	r.writer = open_refresh_lock(r.dir, ".refresh-write.lock")
	if r.writer < 0 {return "registry refresh writer is busy or unsafe"}
	return publish_refresh(r, body.data[:], generation, &latch)
}
