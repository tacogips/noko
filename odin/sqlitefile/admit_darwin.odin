#+build darwin
package sqlitefile

// Admission of a database leaf before SQLite opens it.
//
// A process holds one set of POSIX record locks per inode, and closing any
// descriptor of that inode drops them all, so a second descriptor of our own on
// a live database silently unlocks a writer of this process. An existing leaf is
// therefore never opened here, only inspected by name. A missing one is created
// while every other admission of this process waits, so its descriptor is closed
// before any caller could have opened the database.

import "core:sync"
import "core:sys/posix"

// The device and inode of an admitted leaf.
Leaf :: struct {
	device, inode: u64,
}

// The zero value admits nothing.
Admission :: enum u8 {
	Unsafe, // not a private regular file of this user with one link
	Absent,
	Io,
	Admitted,
}

@(private)
gate: sync.Mutex

// Serialises code of this process that creates a database leaf by name.
lock_names :: proc() {
	sync.mutex_lock(&gate)
}

unlock_names :: proc() {
	sync.mutex_unlock(&gate)
}

// Mode exactly 0600, a regular file of this user with one link.
private_file :: proc(st: posix.stat_t) -> bool {
	return u32(transmute(posix._mode_t)st.st_mode) == 0o100600 && u32(st.st_uid) == u32(posix.geteuid()) && st.st_nlink == 1
}

when ODIN_TEST {
	// A test changes the name around the exclusive create of a missing leaf.
	// The hooks run inside the gate and must not admit. No product build has
	// these variables.
	@(private, thread_local)
	before_create, after_create: proc(dir: posix.FD, name: cstring)
}

// Inspect dir/name without following a link, creating it first when it is
// missing and create is set. Nothing is opened when the name exists. A file
// this call created is admitted only while the name still leads to it.
admit :: proc(dir: posix.FD, name: cstring, create: bool) -> (leaf: Leaf, admission: Admission) {
	lock_names()
	defer unlock_names()
	st: posix.stat_t
	made: Leaf
	creation: Creation
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() != .ENOENT {return {}, .Unsafe}
		if !create {return {}, .Absent}
		when ODIN_TEST {if before_create != nil {before_create(dir, name)}}
		made, creation = make_leaf(dir, name)
		#partial switch creation {
		case .Failed: return {}, .Io
		case .Unsafe: return {}, .Unsafe
		}
		when ODIN_TEST {if creation == .Created && after_create != nil {after_create(dir, name)}}
		if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {return {}, .Unsafe}
	}
	if !private_file(st) {return {}, .Unsafe}
	found := Leaf{u64(st.st_dev), u64(st.st_ino)}
	// Only the loser of a race takes the file another creator put there.
	if creation == .Created && found != made {return {}, .Unsafe}
	return found, .Admitted
}

@(private)
Creation :: enum u8 {
	Failed, // a system call failed
	Unsafe, // the new file is not private
	Lost,   // another process created the name first
	Created,
}

// Create the leaf exclusively and identify it by its own descriptor. leaf is set
// only for Created. The gate is held by the caller.
@(private)
make_leaf :: proc(dir: posix.FD, name: cstring) -> (leaf: Leaf, creation: Creation) {
	fd := posix.openat(dir, name, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return {}, posix.errno() == .EEXIST ? .Lost : .Failed}
	st: posix.stat_t
	// The umask may have narrowed the mode.
	known := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && posix.fstat(fd, &st) == .OK
	// A failed close publishes nothing.
	if posix.close(fd) != .OK || !known {return {}, .Failed}
	if !private_file(st) {return {}, .Unsafe}
	return {u64(st.st_dev), u64(st.st_ino)}, .Created
}
