#+build darwin
package runhost

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
import cr "../commandrun"
import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private)
CHANGE_ENTRIES :: 1024
@(private)
CHANGE_OPS :: 16384
@(private)
CHANGE_BYTES :: 8*1024*1024
@(private)
CHANGE_PATH_BYTES :: 64*1024
@(private)
CHANGE_SELECTED :: 256

@(private)
Change_Budget :: struct {
	operations, entries, n_files, path_bytes: int,
	file_bytes: u64,
	reason: cr.Change_Reason,
	cancel: cr.Cancel_Check,
	cancel_ctx: rawptr,
	fault_at, fault_calls: int, // native descriptor fault sweep only
}

@(private)
change_tick :: proc(b: ^Change_Budget, operations := 1) -> bool {
	if b.reason != .Complete {return false}
	if b.cancel != nil && b.cancel(b.cancel_ctx) {
		b.reason = .Cancelled
		return false
	}
	if operations > CHANGE_OPS-b.operations {
		b.reason = .Limit
		return false
	}
	b.operations += operations
	return !change_inject_fault(b,operations)
}

@(private)
change_inject_fault :: proc(b: ^Change_Budget, calls: int) -> bool {
	when ODIN_TEST {
		prior := b.fault_calls
		b.fault_calls += calls
		if b.reason == .Complete && prior < b.fault_at && b.fault_at <= b.fault_calls {
			b.reason = .IO
			return true
		}
	}
	return false
}

@(private)
change_entry :: proc(b: ^Change_Budget) -> bool {
	if b.entries == CHANGE_ENTRIES {
		b.reason = .Limit
		return false
	}
	b.entries += 1
	return true
}

@(private)
Change_Snapshot :: struct {
	paths: [CHANGE_PATH_BYTES]u8,
	files: [cr.MAX_OBSERVED_FILES]cr.Observed_File,
	seen: [CHANGE_ENTRIES]cr.Directory_Identity,
	n_paths,n_files,n_seen: int,
}

@(private)
Change_Workspace :: struct {
	root,cwd: string,
	identity, storage: cr.Directory_Identity,
}

@(private)
Change_Target :: struct {
	key: rs.Key,
	revision: u64,
}

@(private)
Change_Slot :: struct {
	workspace: Change_Workspace,
	targets: [fr.MAX_CONCURRENCY]Change_Target,
	n_targets: int,
	wave: u32,
	source: rs.Ref,
	limit: u32,
	ready: bool,
	store: posix.FD, // borrowed from the session until the worker joins
	table: Change_Table,
	before,after: Change_Snapshot,
	chunk: [64*1024]u8,
	changes: cr.Changes,
}

@(private)
Change_Table :: struct {
	worker, wave: u32,
	source: rs.Ref,
	valid: bool,
	paths: [CHANGE_SELECTED]fr.Span,
	rows: [fr.MAX_DYNAMIC_ITEMS]Change_Row,
	path_data: [fr.MAX_ITEMS_SOURCE]u8,
	input_data: [fr.MAX_ITEMS_SOURCE]u8,
	n_rows: int,
}

@(private)
Change_Row :: struct {first,count,off,size: int}

@(private)
change_stat_id :: proc(s: posix.stat_t) -> cr.Directory_Identity {
	return {u64(u32(s.st_dev)),u64(s.st_ino)}
}

@(private)
change_stat_mode :: proc(s: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)s.st_mode) & 0o170000
}

@(private)
change_stat_equal :: proc(a,b: posix.stat_t) -> bool {
	return change_stat_id(a) == change_stat_id(b) && a.st_mode == b.st_mode &&
		a.st_nlink == b.st_nlink && a.st_size == b.st_size &&
		a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec &&
		a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec
}

@(private)
change_close :: proc(fd: posix.FD, b: ^Change_Budget) {
	// Cleanup is reserved independently from the operation ceiling.
	closed := posix.close(fd) == .OK
	_ = change_inject_fault(b,1)
	if !closed && b.reason == .Complete {b.reason = .IO}
}

@(private)
change_fstat :: proc(fd: posix.FD, out: ^posix.stat_t, b: ^Change_Budget) -> bool {
	for change_tick(b) {
		if posix.fstat(fd,out) == .OK {return true}
		if rh_errno()^ != EINTR {break}
	}
	if b.reason == .Complete {b.reason = .IO}
	return false
}

@(private)
change_lstat :: proc(fd: posix.FD, leaf: cstring, out: ^posix.stat_t, b: ^Change_Budget) -> (bool, bool) {
	for change_tick(b) {
		if sys_lstatat(fd,leaf,out) == .OK {return true,true}
		if rh_errno()^ == ENOENT {return false,true}
		if rh_errno()^ != EINTR {break}
	}
	if b.reason == .Complete {b.reason = .IO}
	return false,false
}

@(private)
change_open :: proc(fd: posix.FD, leaf: cstring, directory: bool, b: ^Change_Budget) -> posix.FD {
	flags: posix.O_Flags = {.NOFOLLOW,.CLOEXEC,.NONBLOCK}
	if directory {flags += {.DIRECTORY}}
	for change_tick(b) {
		next := sys_openat(fd,leaf,flags)
		if next >= 0 {return next}
		if rh_errno()^ != EINTR {break}
	}
	if b.reason == .Complete {b.reason = .IO}
	return -1
}

@(private)
change_stream :: proc(fd: posix.FD, b: ^Change_Budget) -> posix.DIR {
	dir_fd := change_open(fd,".",true,b)
	if dir_fd < 0 {return nil}
	if change_tick(b) {
		note_scan(i32(dir_fd))
		stream := posix.fdopendir(dir_fd)
		if stream != nil {return stream}
		b.reason = .IO
	}
	change_close(dir_fd,b)
	return nil
}

@(private)
change_stream_close :: proc(stream: posix.DIR, b: ^Change_Budget) {
	closed := posix.closedir(stream) == .OK
	_ = change_inject_fault(b,1)
	if !closed && b.reason == .Complete {b.reason = .IO}
}

@(private)
change_next :: proc(stream: posix.DIR, b: ^Change_Budget) -> (string, bool) {
	for change_tick(b) {
		rh_errno()^ = 0
		entry := posix.readdir(stream)
		if entry != nil {
			if !change_entry(b) {return "",false}
			return string(cstring(rawptr(&entry.d_name[0]))),true
		}
		if rh_errno()^ == 0 {return "",false}
		if rh_errno()^ != EINTR {break}
	}
	if b.reason == .Complete {b.reason = .IO}
	return "",false
}

@(private)
change_exact_leaf :: proc(parent: posix.FD, wanted: string, b: ^Change_Budget) -> bool {
	stream := change_stream(parent,b)
	if stream == nil {return false}
	found := false
	for {
		leaf, more := change_next(stream,b)
		if !more {break}
		if leaf == wanted {
			found = true
			break
		}
	}
	change_stream_close(stream,b)
	return found && b.reason == .Complete
}

// Use the store's canonical spelling, exact kernel path and private ACL
// predicates while charging the observation budget for each operation.
@(private)
change_root :: proc(workspace: Change_Workspace, b: ^Change_Budget) -> posix.FD {
	root := workspace.root
	if !root_spelling_ok(root) || root == "/" {
		b.reason = .Policy
		return -1
	}
	cur: posix.FD = -1
	for change_tick(b) {
		cur = sys_openat(posix.AT_FDCWD,"/",{.DIRECTORY,.NOFOLLOW,.CLOEXEC,.NONBLOCK})
		if cur >= 0 || rh_errno()^ != EINTR {break}
	}
	if cur < 0 {
		if b.reason == .Complete {b.reason = .IO}
		return -1
	}
	keep := false
	defer if !keep {change_close(cur,b)}
	for start := 1; start < len(root); {
		end := start
		for end < len(root) && root[end] != '/' {end += 1}
		name: [fpl.MAX_COMMAND_PATH+1]u8
		copy(name[:],root[start:end])
		child := change_open(cur,cstring(&name[0]),true,b)
		if child < 0 {return -1}
		parent := cur
		cur = child
		change_close(parent,b)
		if !change_tick(b) {return -1}
		if !getpath_equals(i32(cur),root[:end]) {
			b.reason = .Binding
			return -1
		}
		start = end+1
	}
	info: posix.stat_t
	if !change_fstat(cur,&info,b) {return -1}
	if change_stat_id(info) != workspace.identity {
		b.reason = .Binding
		return -1
	}
	if !change_tick(b,2) {return -1}
	if u32(transmute(posix._mode_t)info.st_mode) != 0o040700 ||
		info.st_uid != posix.geteuid() || !fd_acl_private(i32(cur)) {
		b.reason = .Policy
		return -1
	}
	keep = true
	return cur
}

@(private)
change_contains :: proc(dir: posix.FD, wanted: cr.Directory_Identity, b: ^Change_Budget) -> bool {
	cur := change_open(dir,".",true,b)
	if cur < 0 {return false}
	defer change_close(cur,b)
	for {
		info: posix.stat_t
		if !change_fstat(cur,&info,b) {return false}
		if change_stat_id(info) == wanted {return true}
		next := change_open(cur,"..",true,b)
		if next < 0 {return false}
		parent: posix.stat_t
		ok := change_fstat(next,&parent,b)
		old := cur
		cur = next
		change_close(old,b)
		if !ok || b.reason != .Complete || change_stat_id(info) == change_stat_id(parent) {return false}
	}
}

@(private)
change_separate :: proc(root: posix.FD, w: Change_Workspace, store: posix.FD, b: ^Change_Budget) {
	info: posix.stat_t
	if !change_fstat(store,&info,b) {return}
	if change_stat_id(info) != w.storage || change_contains(root,w.storage,b) ||
		change_contains(store,w.identity,b) {
		if b.reason == .Complete {b.reason = .Policy}
	}
}

@(private)
change_named_same :: proc(parent: posix.FD, name: cstring, expected: posix.stat_t, b: ^Change_Budget) {
	now: posix.stat_t
	present, ok := change_lstat(parent,name,&now,b)
	if ok && (!present || !change_stat_equal(expected,now)) {b.reason = .Unstable}
}

@(private)
change_file :: proc(fd: posix.FD, path: string, info: posix.stat_t, out: ^Change_Snapshot, chunk: []u8, b: ^Change_Budget) {
	if info.st_size < 0 || info.st_nlink != 1 {
		b.reason = .Policy
		return
	}
	size := u64(info.st_size)
	if b.n_files == cr.MAX_OBSERVED_FILES || len(path) > CHANGE_PATH_BYTES-b.path_bytes ||
		size > CHANGE_BYTES-b.file_bytes {
		b.reason = .Limit
		return
	}
	b.n_files += 1
	b.path_bytes += len(path)
	b.file_bytes += size
	h: sha2.Context_256
	sha2.init_256(&h)
	left := size
	for left > 0 {
		if !change_tick(b) {return}
		n := posix.read(fd,raw_data(chunk),c.size_t(min(u64(len(chunk)),left)))
		if n < 0 && rh_errno()^ == EINTR {continue}
		if n <= 0 {
			b.reason = .Unstable
			return
		}
		sha2.update(&h,chunk[:int(n)])
		left -= u64(n)
	}
	after: posix.stat_t
	if !change_fstat(fd,&after,b) {return}
	if !change_stat_equal(info,after) {
		b.reason = .Unstable
		return
	}
	row := &out.files[out.n_files]
	row.path = string(out.paths[out.n_paths:][:copy(out.paths[out.n_paths:],path)])
	row.value.size = size
	sha2.final(&h,row.value.digest[:])
	out.n_paths += len(path)
	out.n_files += 1
}

@(private)
change_walk :: proc(parent: posix.FD, relative, path: string, descend, enumerated: bool,
	device: u64, out: ^Change_Snapshot, chunk: []u8, b: ^Change_Budget) {
	if b.reason != .Complete {return}
	end := strings.index_byte(relative,'/')
	if end < 0 {end = len(relative)}
	leaf := relative[:end]
	name: [fpl.MAX_COMMAND_PATH+1]u8
	copy(name[:],leaf)
	leaf_z := cstring(&name[0])
	named: posix.stat_t
	present, checked := change_lstat(parent,leaf_z,&named,b)
	if !checked {return}
	last := end == len(relative)
	if !present {
		if !last || enumerated {b.reason = .Unstable}
		return
	}
	if !enumerated && !change_exact_leaf(parent,leaf,b) {
		if b.reason == .Complete {b.reason = .Policy}
		return
	}
	id := change_stat_id(named)
	dir := change_stat_mode(named) == 0o040000
	if id.device != device || id.inode == 0 || !dir && (!last || change_stat_mode(named) != 0o100000 || named.st_nlink != 1) {
		b.reason = .Policy
		return
	}
	fd := change_open(parent,leaf_z,dir,b)
	if fd < 0 {return}
	defer change_close(fd,b)
	info: posix.stat_t
	if !change_fstat(fd,&info,b) {return}
	if !change_stat_equal(info,named) {
		b.reason = .Unstable
		return
	}
	if last {
		if slice.contains(out.seen[:out.n_seen],id) {
			b.reason = .Policy
			return
		}
		if out.n_seen == len(out.seen) {
			b.reason = .Limit
			return
		}
		out.seen[out.n_seen] = id
		out.n_seen += 1
	}
	switch {
	case !last:
		change_walk(fd,relative[end+1:],path,descend,false,device,out,chunk,b)
	case !dir:
		change_file(fd,path,info,out,chunk,b)
	case descend:
		change_descendants(fd,path,device,out,chunk,b)
	}
	if b.reason == .Complete {change_named_same(parent,leaf_z,info,b)}
}

@(private)
change_descendants :: proc(fd: posix.FD, path: string, device: u64, out: ^Change_Snapshot, chunk: []u8, b: ^Change_Budget) {
	stream := change_stream(fd,b)
	if stream == nil {return}
	defer change_stream_close(stream,b)
	for {
		leaf, more := change_next(stream,b)
		if !more {return}
		if leaf == "." || leaf == ".." {continue}
		if len(leaf) > fpl.MAX_COMMAND_PATH-len(path)-1 {
			b.reason = .Limit
			return
		}
		name: [fpl.MAX_COMMAND_PATH]u8
		n := copy(name[:],path)
		name[n] = '/'
		n += 1 + copy(name[n+1:],leaf)
		full := string(name[:n])
		if !utf8.valid_string(full) || !fpl.change_relative_path(full) {
			b.reason = .Policy
			return
		}
		change_walk(fd,leaf,full,true,true,device,out,chunk,b)
		if b.reason != .Complete {return}
	}
}

@(private)
change_snapshot :: proc(w: Change_Workspace, paths: []string, out: ^Change_Snapshot, chunk: []u8,
	b: ^Change_Budget, store: posix.FD = -1) -> (cwd: cr.Directory_Identity) {
	out.n_files, out.n_paths, out.n_seen = 0, 0, 0
	root := change_root(w,b)
	if root < 0 {return}
	defer change_close(root,b)
	if store >= 0 {change_separate(root,w,store,b)}
	if b.reason != .Complete {return}
	started: posix.stat_t
	if !change_fstat(root,&started,b) {return}
	cwd = w.identity
	if w.cwd != "" {
		cwd = change_cwd(root, w.cwd, w.identity.device, b)
		if b.reason != .Complete {return}
	}
	for path in paths {
		change_walk(root,path,path,true,false,w.identity.device,out,chunk,b)
		if b.reason != .Complete {return}
	}
	ended: posix.stat_t
	if !change_fstat(root,&ended,b) {return}
	if !change_stat_equal(started,ended) {
		b.reason = .Unstable
		return
	}
	again := change_root(w,b)
	if again < 0 {return}
	if store >= 0 {change_separate(again,w,store,b)}
	if b.reason == .Complete && w.cwd != "" {
		other := change_cwd(again,w.cwd,w.identity.device,b)
		if b.reason == .Complete && cwd != other {b.reason = .Binding}
	}
	change_close(again,b)
	slice.sort_by(out.files[:out.n_files],proc(x,y: cr.Observed_File) -> bool {return x.path < y.path})
	return
}

@(private)
change_cwd :: proc(parent: posix.FD, path: string, device: u64, b: ^Change_Budget) -> cr.Directory_Identity {
	end := strings.index_byte(path,'/')
	if end < 0 {end = len(path)}
	leaf := path[:end]
	if !change_exact_leaf(parent,leaf,b) {
		if b.reason == .Complete {b.reason = .Policy}
		return {}
	}
	name: [fpl.MAX_COMMAND_PATH+1]u8
	copy(name[:],leaf)
	z := cstring(&name[0])
	fd := change_open(parent,z,true,b)
	if fd < 0 {return {}}
	defer change_close(fd,b)
	info: posix.stat_t
	if !change_fstat(fd,&info,b) {return {}}
	id := change_stat_id(info)
	if id.device != device {
		b.reason = .Policy
		return {}
	}
	if end < len(path) {id = change_cwd(fd,path[end+1:],device,b)}
	if b.reason == .Complete {change_named_same(parent,z,info,b)}
	return id
}

@(private)
change_paths :: proc(table: ^Change_Table, row: Change_Row, paths: ^[fpl.MAX_CHANGE_PATHS_PER_ITEM]string) -> []string {
	for i in 0 ..< row.count {
		path := table.paths[row.first+i]
		paths[i] = string(table.path_data[path.off:][:path.len])
	}
	return paths[:row.count]
}

@(private)
Change_Source_Replay :: struct {
	s: ^Session,
	receipt: rs.Receipt,
	buf: []u8,
	head, next: ^rs.Workspace,
	a, b: rs.Workspace,
	failed, found: bool,
	n: int,
}

@(private)
observe_change_source :: proc(ctx: rawptr, revision: u64, _: st.Digest, record: ^rs.Record) {
	p := (^Change_Source_Replay)(ctx)
	if p.failed || p.found || revision > p.receipt.revision {return}
	if record == nil {
		// The stream first identifies its header at revision one.
		p.failed = revision != 1 || p.head.revision != 1
		return
	}
	if revision != p.head.revision+1 {
		p.failed = true
		return
	}
	if revision == p.receipt.revision {
		key := record.event.key
		bytes := rs.input_view(p.head)
		p.found = record.event.op == .Complete && record.event.outcome == .Success &&
			key.ticket == p.receipt.ticket && key.attempt == p.receipt.attempt &&
			key.identity == p.s.identity && len(bytes) <= len(p.buf) && ref_of(bytes) == p.receipt.output
		if p.found {p.n = copy(p.buf,bytes)}
		return
	}
	ref, needed, shaped := rs.record_payload(p.s.plan,p.s.header,record^)
	if !shaped {
		p.failed = true
		return
	}
	bytes: [fr.MAX_RESULT_BYTES]u8
	payload: []u8
	if needed {
		n, reason := result_reader(&p.s.result_ctx,record.event.key,ref,bytes[:])
		if reason != .None {
			p.failed = true
			return
		}
		payload = bytes[:n]
	}
	if !rs.apply_record(p.head,p.s.plan,record^,payload,p.next) {
		p.failed = true
		return
	}
	p.head,p.next = p.next,p.head
}

// Only effectful steps own result blobs. For a local source, recover the same
// bytes the journal validator used: a literal from the pinned plan, or a pass
// from its confirmed input. The exact receipt digest is checked in both cases.
@(private)
change_source_bytes :: proc(s: ^Session, r: rs.Receipt, buf: []u8) -> (int, bool) {
	kind := fr.plan_node_kind(s.plan,r.ticket.step)
	#partial switch kind {
	case .Literal:
		text := fr.plan_literal(s.plan,r.ticket.step)
		if len(text) > len(buf) {return 0,false}
		return copy(buf,text),true
	case .Pass:
		p, err := new(Change_Source_Replay,s.a)
		if err != nil {return 0,false}
		defer {
			mem.zero_explicit(p,size_of(Change_Source_Replay))
			free(p,s.a)
		}
		p.s,p.receipt,p.buf,p.head,p.next = s,r,buf,&p.a,&p.b
		if !rs.create(p.head,s.plan,s.header) {return 0,false}
		p.head.pause_uncertain = s.head.pause_uncertain
		h, summary, status := st.committed(s.root_fd,s.identity.run_id,observe = observe_change_source,observe_ctx = p)
		if status.reason != .None || h != s.header || summary.revision != s.stamp.revision ||
			summary.digest != s.stamp.digest || p.failed || !p.found {return 0,false}
		return p.n,true
	}
	key := rs.Key{identity = s.identity,ticket = r.ticket,attempt = r.attempt}
	n, reason := result_reader(&s.result_ctx,key,r.output,buf)
	return n,reason == .None
}

// Read the intact confirmed result before decoding any item. Table strings
// are represented by offsets so the coordinator may copy the table to a slot.
@(private)
change_table_read :: proc(s: ^Session, b: fpl.Change_Binding, tracking: fpl.Change_Tracking, wave: u32,
	r: rs.Receipt, table: ^Change_Table) -> bool {
	buf: [fr.MAX_ITEMS_SOURCE]u8
	n, known := change_source_bytes(s,r,buf[:])
	if !known || n < 0 || n > len(buf) || ref_of(buf[:n]) != r.output {return false}
	edge, ok := fpl.items_source(&s.admitted.handle,b.edge)
	if !ok || !edge.dynamic_items || !fpl.change_source_pointer(buf[:n],edge.pointer,s.a) {return false}
	spans: [fr.MAX_DYNAMIC_ITEMS]fr.Span
	count, refusal := fr.items_find(buf[:n],edge.pointer,&spans)
	if refusal != .None || count == 0 {return false}
	next_path, next_byte := 0,0
	for k in 0 ..< int(count) {
		span := spans[k]
		start := next_byte
		paths: [fpl.MAX_CHANGE_PATHS_PER_ITEM]string
		found, used, valid := fpl.change_item_paths(buf[span.off:][:span.len],tracking.paths_from,table.path_data[start:],&paths)
		if !valid || found > CHANGE_SELECTED-next_path {return false}
		for path, j in paths[:found] {
			off := uintptr(raw_data(path))-uintptr(&table.path_data[0])
			table.paths[next_path+j] = {u32(off),u32(len(path))}
		}
		table.rows[k] = {first = next_path, count = found}
		next_path += found
		next_byte += used
	}
	fr.items_decode(buf[:n],&spans,count)
	copy(table.input_data[:],buf[:n])
	for k in 0 ..< int(count) {
		table.rows[k].off = int(spans[k].off)
		table.rows[k].size = int(spans[k].len)
	}
	table.worker, table.wave, table.source, table.n_rows = u32(b.worker),wave,r.output,int(count)
	return true
}

@(private)
change_current_targets :: proc(s: ^Session, step: u32, slot: ^Change_Slot) -> bool {
	slot.n_targets, slot.wave = 0,0
	for active in rs.active_view(s.head) {
		if active.key.ticket.step != step || active.phase != .Dispatched {continue}
		ticket := active.key.ticket
		if active.lost || active.dispatch_revision == 0 || active.key.identity != s.identity ||
			ticket.wave == 0 || slot.wave != 0 && slot.wave != ticket.wave ||
			slot.n_targets == len(slot.targets) {return false}
		for prior in slot.targets[:slot.n_targets] {
			if prior.key.ticket == ticket {return false}
		}
		slot.wave = ticket.wave
		slot.targets[slot.n_targets] = {active.key,active.dispatch_revision}
		slot.n_targets += 1
	}
	return slot.n_targets > 0
}

@(private)
change_preflight_signal :: proc(ctx: rawptr) -> bool {
	s := (^Session)(ctx)
	return s.force_cancel || s.platform.signalled != nil && s.platform.signalled(s.platform.ctx)
}

@(private)
change_prepare :: proc(s: ^Session, b: fpl.Change_Binding, tracking: fpl.Change_Tracking, cwd: string, slot: ^Change_Slot) -> bool {
	if !step_authority(s,.Command,u32(b.worker),false) || !change_current_targets(s,u32(b.worker),slot) {
		return false
	}
	r, exists := rs.receipt(s.head,{run_id = s.identity.run_id, serial = slot.wave, step = u32(b.source)})
	if !exists || r.disposition != .Success || r.output.size == 0 {return false}
	slot.source = r.output
	slot.limit = tracking.observation_inline_limit
	slot.store = posix.FD(s.root_fd)
	// lifetime: command_dir and cwd borrow the session request and admitted plan until join.
	slot.workspace = {s.req.command_dir, cwd,
		{tracking.root_identity.device,tracking.root_identity.inode},{s.device,s.inode}}
	if cwd != "" && !fpl.change_relative_path(cwd) {return false}
	if s.command.table == nil {
		table, err := new(Change_Table,s.a)
		if err != nil {return false}
		s.command.table = table
	}
	table := s.command.table
	if !table.valid || table.worker != u32(b.worker) || table.wave != slot.wave || table.source != r.output {
		mem.zero_explicit(table,size_of(Change_Table))
		if !change_table_read(s,b,tracking,slot.wave,r,table) {return false}
		// lifetime: the synchronous coordinator pass borrows s. Workers
		// receive only the copied table and the job's own cancellation poll.
		budget := Change_Budget{cancel = change_preflight_signal,cancel_ctx = s}
		for row in table.rows[:table.n_rows] {
			sample, clock_lost := current_sample(s)
			if stop_wins(s,sample,clock_lost) {return false}
			picked: [fpl.MAX_CHANGE_PATHS_PER_ITEM]string
			_ = change_snapshot(slot.workspace,change_paths(table,row,&picked),&slot.before,slot.chunk[:],&budget,slot.store)
			if budget.reason != .Complete {return false}
		}
		sample, clock_lost := current_sample(s)
		if stop_wins(s,sample,clock_lost) {return false}
		table.valid = true
	}
	for target in slot.targets[:slot.n_targets] {
		if target.key.ticket.item >= u32(table.n_rows) {return false}
	}
	slot.table = table^
	return true
}

@(private)
change_target :: proc(slot: ^Change_Slot, ticket: fr.Ticket, input: string) -> (Change_Target, Change_Row, bool) {
	if !slot.ready || ticket.wave == 0 || ticket.wave != slot.wave || ticket.item >= u32(slot.table.n_rows) {
		return {},{},false
	}
	row := slot.table.rows[ticket.item]
	if input != string(slot.table.input_data[row.off:][:row.size]) {return {},{},false}
	for target in slot.targets[:slot.n_targets] {
		if target.key.ticket == ticket {return target,row,true}
	}
	return {},{},false
}

@(private)
change_work :: proc(slot: ^Command_Slot, job: ^fr.Job) {
	tracking := slot.change
	defer {
		mem.zero_explicit(tracking,size_of(Change_Slot))
		mem.zero_explicit(&slot.capture,size_of(cr.Capture))
	}
	ticket := job.eff.ticket
	target,row,bound := change_target(tracking,ticket,job.eff.input)
	if !bound {
		fr.job_command_lost(job,true)
		return
	}
	picked: [fpl.MAX_CHANGE_PATHS_PER_ITEM]string
	paths := change_paths(&tracking.table,row,&picked)
	selection, selected := cr.selection_digest(paths)
	if !selected {
		fr.job_command_lost(job,true)
		return
	}
	budget := Change_Budget{cancel = fr.job_cancelled, cancel_ctx = job}
	cwd := change_snapshot(tracking.workspace,paths,&tracking.before,tracking.chunk[:],&budget,tracking.store)
	if budget.reason == .Cancelled || fr.job_cancelled(job) {
		fr.job_command_stopped(job)
		return
	}
	if budget.reason != .Complete {
		fr.job_command_lost(job,true)
		return
	}
	r := slot.request
	r.stdin = transmute([]u8)job.eff.input
	r.pin = {tracking.workspace.root,tracking.workspace.identity,cwd}
	end,status := cr.run(string(slot.guard[:slot.guard_n]),r,slot.limits,fr.job_cancelled,job,&slot.capture,slot.a)
	switch status {
	case .Not_Launched: fr.job_command_lost(job,true)
	case .Lost: fr.job_command_lost(job,false)
	case .Cancelled: fr.job_command_stopped(job)
	case .Ended:
		budget = {cancel = fr.job_cancelled,cancel_ctx = job}
		after_cwd := change_snapshot(tracking.workspace,paths,&tracking.after,tracking.chunk[:],&budget,tracking.store)
		if budget.reason == .Complete && after_cwd != cwd {budget.reason = .Binding}
		if budget.reason == .Complete && !cr.merge_observations(
			tracking.before.files[:tracking.before.n_files],
			tracking.after.files[:tracking.after.n_files],&tracking.changes) {
			budget.reason = .Unstable
		}
		cr.mask_secrets(&slot.capture,slot.hidden[:slot.n_hidden])
		origin := cr.Change_Origin{
			source = tracking.source.hash, source_size = tracking.source.size,
			selection = selection, wave = ticket.wave, item = ticket.item,
			serial = ticket.serial, attempt = target.key.attempt,
		}
		result: [cr.RESULT_BYTES]u8
		defer mem.zero_explicit(&result,size_of(result))
		n, failed, ok := cr.render_change_result(result[:],slot.form,slot.accept,end,&slot.capture,
			origin,budget.reason,&tracking.changes,tracking.limit,slot.hidden[:slot.n_hidden])
		if !ok {
			fr.job_command_lost(job,false)
			return
		}
		fr.job_command_done(job,result[:n],failed)
	}
}
