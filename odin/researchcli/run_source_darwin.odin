#+build darwin
package researchcli

import rs "../research"
import wb "../workboard"
import "core:strings"
import "core:sys/posix"

@(private)
RUN_UNAVAILABLE :: "research run evidence is not available"

@(private)
Grant :: struct {
	bytes: [512]u8,
	size: int,
	device, inode: u64,
}

@(private)
Run_Source :: struct {
	reader: rs.Run_Reader,
	path: string, // owned by ask
	grant: Grant,
	id, generation: u64,
	stamp: rs.Run_Stamp,
	projection: [rs.RUN_PROJECTION_BYTES]u8,
	key: [rs.RUN_KEY_BYTES]u8,
	key_size: int,
}

@(private)
read_grant :: proc(path: string) -> (Grant, bool) {
	slash := strings.last_index_byte(path, '/')
	if slash <= 0 || len(path) > PATH_LIMIT {return {}, false}
	leaf := path[slash+1:]
	if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." || strings.index_byte(leaf, 0) >= 0 {return {}, false}
	dir := walk(path[:slash], true)
	if dir < 0 {return {}, false}
	name: [256]u8
	copy(name[:], leaf)
	fd := posix.openat(posix.FD(dir), cstring(&name[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {})
	if fd < 0 {
		_ = posix.close(posix.FD(dir))
		return {}, false
	}
	st, end, named: posix.stat_t
	grant: Grant
	valid := posix.fstat(fd, &st) == .OK && safe_grant(st)
	if valid {
		grant.size = int(st.st_size)
		grant.device, grant.inode = u64(u32(st.st_dev)), u64(st.st_ino)
		at := 0
		for at < grant.size {
			n := posix.read(fd, &grant.bytes[at], uint(grant.size - at))
			if n < 0 && posix.errno() == .EINTR {continue}
			if n <= 0 {break}
			at += int(n)
		}
		extra: u8
		for {
			n := posix.read(fd, &extra, 1)
			if n < 0 && posix.errno() == .EINTR {continue}
			valid = at == grant.size && n == 0
			break
		}
		valid = valid && posix.fstat(fd, &end) == .OK &&
			posix.fstatat(posix.FD(dir), cstring(&name[0]), &named, {.SYMLINK_NOFOLLOW}) == .OK &&
			same_grant_stat(st, end) && same_grant_stat(st, named)
	}
	file_closed := posix.close(fd) == .OK
	dir_closed := posix.close(posix.FD(dir)) == .OK
	if !valid || !file_closed || !dir_closed {return {}, false}
	return grant, true
}

@(private)
safe_grant :: proc(st: posix.stat_t) -> bool {
	return posix.S_ISREG(st.st_mode) && st.st_uid == posix.geteuid() &&
		transmute(u16)st.st_mode & 0o7177 == 0 && transmute(u16)st.st_mode & 0o400 != 0 &&
		st.st_nlink == 1 && st.st_size > 0 && st.st_size <= 512
}

@(private)
same_grant_stat :: proc(a, b: posix.stat_t) -> bool {
	return safe_grant(b) && a.st_dev == b.st_dev && a.st_ino == b.st_ino &&
		a.st_size == b.st_size && a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private)
grant_number :: proc(text: string, allow_zero := false) -> (u64, bool) {
	if allow_zero && text == "0" {return 0, true}
	return rs.positive_decimal(text)
}

@(private)
grant_scope :: proc(b: ^Binding, g: ^Grant, id: u64) -> (revision, generation: u64, head: string, ok: bool) {
	if g.size <= 1 || g.bytes[g.size-1] != '\n' {return}
	line := string(g.bytes[:g.size-1])
	fields: [12]string
	for i in 0..<len(fields)-1 {
		at := strings.index_byte(line, ' ')
		if at <= 0 {return}
		fields[i], line = line[:at], line[at+1:]
	}
	fields[11] = line
	chosen := b.policy.capture.chosen
	topic := wb.topic_string(&chosen.id)
	if fields[0] != "read-run-v1" || fields[4] != topic || !rs.run_hex_valid(fields[10]) {return}
	topics, runs := b.dirs[.Topics], b.dirs[.Runs]
	values := []u64{b.owner, topics.device, topics.ino, chosen.revision, runs.device, runs.ino, id}
	for expected, i in values {
		indices := [7]int{1, 2, 3, 5, 6, 7, 8}
		value, valid := grant_number(fields[indices[i]], i == 1 || i == 4)
		if !valid || value != expected {return}
	}
	rev, revision_ok := rs.positive_decimal(fields[9])
	gen, generation_ok := rs.positive_decimal(fields[11])
	if !revision_ok || !generation_ok {return}
	return rev, gen, fields[10], true
}

@(private)
read_run_source :: proc(b: ^Binding, run: ^Run_Source, projection: []u8) -> (rs.Run_Stamp, Grant, u64, bool) {
	grant, read := read_grant(run.path)
	if !read || (run.key_size != 0 && grant != run.grant) {return {}, {}, 0, false}
	rev, generation, head, scoped := grant_scope(b, &grant, run.id)
	dir := b.dirs[.Runs]
	if !scoped || run.reader == nil || !policy_directory_current(dir) {return {}, {}, 0, false}
	stamp, confirmed := run.reader(dir.path, run.id, projection)
	hex: [64]u8
	if !confirmed || stamp.id != run.id || stamp.inode == 0 || stamp.revision != rev ||
	   rs.run_hex(stamp.head, &hex) != head || stamp.size <= 0 || stamp.size > len(projection) ||
	   !policy_directory_current(dir) {return {}, {}, 0, false}
	after, grant_current := read_grant(run.path)
	if !grant_current || after != grant {return {}, {}, 0, false}
	return stamp, grant, generation, true
}

@(private)
gather_run :: proc(b: ^Binding, run: ^Run_Source, topic: wb.Topic_ID) -> ([]Source, bool) {
	if b.policy.phase != .Eligible || b.policy.capture.chosen.id != topic {return nil, false}
	stamp, grant, generation, authorized := read_run_source(b, run, run.projection[:])
	if !authorized {return nil, false}
	projection := string(run.projection[:stamp.size])
	dir := b.dirs[.Runs]
	key := rs.run_key(b.owner, wb.topic_string(&b.policy.capture.chosen.id), {dir.device, dir.ino}, stamp, projection, &run.key)
	if key == "" {return nil, false}
	policy := b.policy
	list: Source_Buffer
	defer source_strings_release(list.items[:list.count], context.allocator)
	remaining := rs.RUN_PROJECTION_BYTES
	kept, stored := source_keep(&list, &policy.capture, topic, key, projection, &remaining, context.allocator)
	if !kept || !stored {return nil, false}
	result, allocated := source_finish(&list, context.allocator)
	if !allocated {return nil, false}
	run.stamp, run.grant, run.generation, run.key_size = stamp, grant, generation, len(key)
	policy.capture.sealed = true
	policy.phase = .Gathered
	b.policy = policy
	return result, true
}

@(private)
run_source_current :: proc(b: ^Binding) -> bool {
	run := b.run
	if run == nil || run.key_size == 0 {return false}
	projection: [rs.RUN_PROJECTION_BYTES]u8
	stamp, grant, generation, authorized := read_run_source(b, run, projection[:])
	if !authorized || stamp != run.stamp {return false}
	key := string(run.key[:run.key_size])
	return rs.run_publication_allowed(authorized, grant == run.grant && generation == run.generation,
		projection == run.projection, key, {key})
}

// The caller checks policy before opening evidence. Confirm it again after
// the read, which has its own grant and run identity checks.
@(private)
confirm_answer_run :: proc(b: ^Binding, topic: wb.Topic_ID) -> string {
	if b.run == nil {return ""}
	if !run_source_current(b) {return RUN_UNAVAILABLE}
	if !policy_admit(b, topic) {return "research topic is not available"}
	return ""
}
