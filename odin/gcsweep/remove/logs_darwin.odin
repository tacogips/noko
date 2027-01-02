#+build darwin
package gcsweep_remove

// Removal of selected logs. A log goes only while this process holds its file
// lock and every fact equals the listed one.

import gs ".."
import gsl "../local"
import "core:mem"
import "core:sys/posix"

@(private)
Directory_Identity :: struct {
	dev, ino: u64,
}

@(private)
LOG_GENERATION :: u64(1)

// The listed and the opened facts come from the same builder, so a difference
// is a change of the file and never a change of the rule.
@(private)
log_evidence :: proc(r: Logs_Request, dir: Directory_Identity, dev, ino, size, links: u64, owner, permissions: u32, mtime_ns, ctime_ns: i128, kind: gs.Entry_Kind) -> gs.Evidence {
	return {
		limits = r.limits,
		scope = r.kind,
		store = dir.ino,
		root_dev = dir.dev,
		root_ino = dir.ino,
		parent_dev = dir.dev,
		parent_ino = dir.ino,
		dev = dev,
		ino = ino,
		kind = kind,
		owner = owner,
		permissions = permissions,
		links = links,
		size = size,
		mtime_ns = mtime_ns,
		ctime_ns = ctime_ns,
		generation = LOG_GENERATION,
	}
}

// Remove one selected log. `false` means that the whole category must stop.
@(private)
remove_one :: proc(
	r: Logs_Request,
	directory: i32,
	identity: Directory_Identity,
	listed: gs.Log_Entry,
	id: u64,
	remaining: u64,
	removal: ^gs.Log_Removal,
) -> bool {
	if !proceed(.Before_Unlink, listed.name) {return true}
	c: gsl.Cname
	leaf, leaf_ok := gsl.cname(&c, listed.name)
	if !leaf_ok {return false}
	fd := i32(posix.openat(posix.FD(directory), leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC}))
	if fd < 0 {
		removal.changed += 1
		return true
	}
	defer gsl.close_fd(fd)
	if gcrm_flock(fd, LOCK_EX_NB) != 0 {
		if gcrm_errno()^ == EWOULDBLOCK {removal.locked += 1} else {removal.changed += 1}
		return true
	}
	opened, stated := gsl.stat_fd(fd)
	if !stated || opened.links != 1 || opened.uid != u32(posix.geteuid()) {
		removal.changed += 1
		return true
	}
	planned := log_evidence(
		r, identity, listed.dev, listed.ino, listed.size, listed.links, listed.owner, listed.permissions,
		listed.mtime_ns, listed.ctime_ns, listed.kind,
	)
	fresh := log_evidence(
		r, identity, opened.dev, opened.ino, opened.size, opened.links, opened.uid, opened.mode & 0o7777,
		opened.mtime_ns, opened.ctime_ns, gsl.kind_of(opened),
	)
	// `closed` means here that the grace period passed and no process holds a
	// lock on the file.
	request := gs.Commit_Request {
		id = id,
		mode = r.mode,
		authority = gs.Verified {
			store = identity.ino,
			dev = opened.dev,
			ino = opened.ino,
			generation = LOG_GENERATION,
			closed = true,
			exclusion_held = true,
		},
		selected = true,
		planned = planned,
		fresh = fresh,
		now_ns = r.now_ns,
		remaining = remaining,
		min_age = gs.LOG_GRACE_NANOS,
	}
	// Each selected index is visited once, so nothing is committed twice.
	if gs.commit(request, nil) != .Committed {
		removal.changed += 1
		return true
	}
	named, code := gsl.stat_at(directory, listed.name)
	if code != 0 || named.dev != opened.dev || named.ino != opened.ino {
		removal.changed += 1
		return true
	}
	if stopping(r.stop) {return false}
	if posix.unlinkat(posix.FD(directory), leaf, {}) != .OK {
		if gcrm_errno()^ == ENOENT {
			removal.changed += 1
			return true
		}
		return false
	}
	removal.count += 1
	removal.bytes += opened.size
	return true
}

// Remove the logs that age or the byte cap select, oldest first. `Preview`
// does nothing. `ok == false` stops the category; `removal` still counts what
// was removed.
remove_logs :: proc(r: Logs_Request, allocator: mem.Allocator) -> (removal: gs.Log_Removal, ok: bool) {
	if r.mode != .Apply {return {}, true}
	fd, _, state := gsl.open_private(r.base, r.parts)
	if state != .Safe {return {}, false}
	defer gsl.close_fd(fd)
	dir_stat, stated := gsl.stat_fd(fd)
	if !stated {return {}, false}
	identity := Directory_Identity{dir_stat.dev, dir_stat.ino}
	selected, planned, planned_ok := gs.select_logs(r.entries, r.limits, r.now_ns, gs.LOG_WORK_LIMIT, allocator)
	if !planned_ok {return {}, false}
	defer delete(selected, allocator)
	remaining := planned.before
	for position, i in selected {
		if !remove_one(r, fd, identity, r.entries[position], u64(i) + 1, remaining, &removal) {
			return removal, false
		}
		remaining = planned.before - removal.bytes
	}
	return removal, true
}
