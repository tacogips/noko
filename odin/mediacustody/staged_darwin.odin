#+build darwin
package mediacustody

import px "core:sys/posix"
import "core:mem"
import "../darwinfs"

@(private)
STAGE :: cstring("media-stage")
INPUTS :: cstring("media-inputs")
@(private)
MANIFEST :: cstring("manifest")

// Stage runs with the exclusive run owner already held. It publishes the
// directory as a unit. An indeterminate publication must be kept for recovery.
stage :: proc(host, operator_inputs: px.FD, scope: Context, leaves: []Input_Leaf) -> ([32]u8, Status) {
	if len(leaves) > MAX_INPUTS {return {}, .Refused}
	rows: [MAX_INPUTS]Input
	for row, i in leaves {
		if !valid_leaf(row.leaf) {return {}, .Refused}
		rows[i] = row.input
	}
	manifest: [MAX_MANIFEST_SIZE]u8
	n, encoded := encode(scope, rows[:len(leaves)], manifest[:])
	host_stat, host_ok := private_directory(host, scope.device)
	if !encoded || !host_ok {return {}, .Refused}
	if len(leaves) != 0 {
		if _, valid := private_directory(operator_inputs); !valid {return {}, .Refused}
	}
	if px.mkdirat(host, STAGE, px.S_IRWXU) != .OK {return {}, .Io}
	dir := px.openat(host, STAGE, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	held, valid := private_directory(dir, scope.device)
	if !valid || !directory_named(host, STAGE, held) {return {}, close(dir, .Changed)}
	created: [MAX_INPUTS + 1]px.stat_t
	if populated := fill_stage(dir, operator_inputs, leaves, manifest[:n], scope.device, &created); populated != .Ok {
		clean := rollback_stage(host, dir, held, &created)
		return {}, close(dir, populated if clean else .Io)
	}
	if !directory_named(host, STAGE, held) {return {}, close(dir, .Changed)}
	if !darwinfs.rename_exclusive(i32(host), STAGE, i32(host), INPUTS) {
		_ = rollback_stage(host, dir, held, &created)
		return {}, close(dir, .Io)
	}
	current, present := private_directory(host, scope.device)
	stable := present && current.st_ino == host_stat.st_ino &&
	          directory_named(host, INPUTS, held) && sync_file(host)
	result := close(dir, .Ok if stable else .Io)
	if result != .Ok {return {}, result}
	return digest(manifest[:n]), .Ok
}

@(private)
create_file :: proc(dir: px.FD, name: cstring) -> px.FD {
	return px.openat(dir, name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {.IRUSR, .IWUSR})
}

@(private)
fill_stage :: proc(dir, inputs: px.FD, leaves: []Input_Leaf, manifest: []u8, device: u64, created: ^[MAX_INPUTS + 1]px.stat_t) -> Status {
	input_info, _ := private_directory(inputs)
	for row, i in leaves {
		ordinal: [4]u8
		name := file_name(i, &ordinal)
		fd := create_file(dir, name)
		if fd < 0 {return .Io}
		before, ok := file_snapshot(dir, name, fd, device)
		if !ok || before.st_size != 0 {return close(fd, .Changed)}
		created[i] = before
		leaf: [256]u8
		result := transfer(inputs, leaf_name(row.leaf, &leaf), media_device(input_info.st_dev), row.input, fd)
		if result != .Ok {return close(fd, result)}
		after, stable := file_snapshot(dir, name, fd, device)
		synced := stable && after.st_ino == before.st_ino && after.st_size == px.off_t(row.input.size) && sync_file(fd)
		if result = close(fd, .Ok if synced else .Io); result != .Ok {return result}
	}
	fd := create_file(dir, MANIFEST)
	if fd < 0 {return .Io}
	before, ok := file_snapshot(dir, MANIFEST, fd, device)
	if !ok || before.st_size != 0 {return close(fd, .Changed)}
	created[MAX_INPUTS] = before
	if !write_all(fd, manifest) || !sync_file(fd) {return close(fd, .Io)}
	after, stable := file_snapshot(dir, MANIFEST, fd, device)
	closed := close(fd, .Ok)
	return .Ok if closed == .Ok && stable && after.st_ino == before.st_ino &&
	              after.st_size == px.off_t(len(manifest)) && sync_file(dir) else .Io
}

@(private)
rollback_stage :: proc(host, dir: px.FD, held: px.stat_t, created: ^[MAX_INPUTS + 1]px.stat_t) -> bool {
	if !directory_named(host, STAGE, held) {return false}
	ok := true
	for file, i in created {
		if file.st_ino == 0 {continue}
		ordinal: [4]u8
		name := MANIFEST if i == MAX_INPUTS else file_name(i, &ordinal)
		current: px.stat_t
		if px.fstatat(dir, name, &current, {.SYMLINK_NOFOLLOW}) != .OK ||
		   current.st_dev != file.st_dev || current.st_ino != file.st_ino ||
		   current.st_uid != file.st_uid || current.st_mode != file.st_mode || current.st_nlink != 1 {
			ok = false
			continue
		}
		if px.unlinkat(dir, name, {}) != .OK {ok = false}
	}
	if !ok || !directory_named(host, STAGE, held) || px.unlinkat(host, STAGE, {.REMOVEDIR}) != .OK {return false}
	return sync_file(host)
}

@(private)
open_inputs :: proc(host: px.FD, device: u64) -> (px.FD, px.stat_t, Status) {
	if _, host_ok := private_directory(host, device); !host_ok {return -1, {}, .Refused}
	fd := px.openat(host, INPUTS, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, {}, .Missing if px.errno() == .ENOENT else .Refused}
	info, valid := private_directory(fd, device)
	if !valid || !directory_named(host, INPUTS, info) {return -1, {}, close(fd, .Changed)}
	return fd, info, .Ok
}

// Reopens the published manifest and verifies all staged input bytes. Manifest
// node names borrow dst. The host must compare digest and scope to its binding.
verify :: proc(host: px.FD, device: u64, dst: []u8) -> (Manifest, [32]u8, Status) {
	dir, held, opened := open_inputs(host, device)
	if opened != .Ok {return {}, {}, opened}
	n, read := read_manifest(dir, device, dst[:min(len(dst), MAX_MANIFEST_SIZE)])
	if read != .Ok {return {}, {}, close(dir, read)}
	m, valid := decode(dst[:n])
	if !valid || m.scope.device != device {return {}, {}, close(dir, .Changed)}
	for row, i in m.rows[:m.count] {
		ordinal: [4]u8
		if status := transfer(dir, file_name(i, &ordinal), device, row); status != .Ok {
			return {}, {}, close(dir, status)
		}
	}
	result := close(dir, .Ok if directory_named(host, INPUTS, held) else .Changed)
	if result != .Ok {return {}, {}, result}
	return m, digest(dst[:n]), .Ok
}

@(private)
read_manifest :: proc(dir: px.FD, device: u64, dst: []u8) -> (int, Status) {
	fd := px.openat(dir, MANIFEST, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return 0, .Changed}
	before, valid := file_snapshot(dir, MANIFEST, fd, device)
	if !valid || before.st_size == 0 || before.st_size > px.off_t(len(dst)) {return 0, close(fd, .Changed)}
	n := int(before.st_size)
	at := 0
	for at < n {
		count, read := read_some(fd, dst[at:n])
		if !read || count == 0 {return 0, close(fd, .Io)}
		at += count
	}
	extra: [1]u8
	count, eof := read_some(fd, extra[:])
	after, stable := file_snapshot(dir, MANIFEST, fd, device)
	result := close(fd, .Ok if eof && count == 0 && stable && same_file(before, after) else .Changed)
	return n if result == .Ok else 0, result
}

// Returns an owned snapshot of the selected verified ordinal. The consumer
// deletes it with a after all external work using it has physically joined.
input_bytes :: proc(host: px.FD, device: u64, m: ^Manifest, index: int, a: mem.Allocator) -> ([]u8, Status) {
	if m == nil || index < 0 || index >= m.count || m.count > MAX_INPUTS || m.scope.device != device {
		return nil, .Refused
	}
	row := m.rows[index]
	if row.size == 0 || row.size > MAX_INPUT_SIZE {return nil, .Refused}
	dir, held, opened := open_inputs(host, device)
	if opened != .Ok {return nil, opened}
	bytes, err := make([]u8, int(row.size), a)
	if err != nil {return nil, close(dir, .Memory)}
	ordinal: [4]u8
	status := transfer(dir, file_name(index, &ordinal), device, row, snapshot = bytes)
	if status == .Ok && !directory_named(host, INPUTS, held) {status = .Changed}
	status = close(dir, status)
	if status != .Ok {
		mem.zero_slice(bytes)
		delete(bytes, a)
		return nil, status
	}
	return bytes, .Ok
}
