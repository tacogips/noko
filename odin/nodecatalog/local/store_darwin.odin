#+build darwin
// The installed plugin store of one root, read under its shared lock. Nothing
// is created or written. Contract: docs/migration/noko-plugin-catalog.md
package nodecataloglocal

import nc ".."
import px "../../pluginexec"
import reg "../../pluginregistry"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Empty in every shipped build. A value selects one seeded defect.
@(private)
MUTANT :: #config(NODECATALOG_MUTANT, "")

foreign import nodecatalog_libc "system:c"

@(default_calling_convention = "c")
foreign nodecatalog_libc {
	@(private, link_name = "flock")
	nodecatalog_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
STORE_INDEX :: "registry.json"
@(private)
STORE_LOCK :: ".registry.lock"
@(private)
STORE_JOURNAL :: ".installed-transaction.json"
@(private)
PLUGIN_MANIFEST :: "noko-plugin.toml"

@(private)
owned :: proc(st: posix.stat_t) -> bool {
	return u32(st.st_uid) == u32(posix.geteuid())
}

@(private)
permissions :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode) & 0o777
}

// A regular, single-link 0600 file of the caller.
@(private)
private_file :: proc(st: posix.stat_t) -> bool {
	return posix.S_ISREG(st.st_mode) && owned(st) && permissions(st) == 0o600 && st.st_nlink == 1
}

// The shared lock of the store. ok is false when the lock file is missing or
// unsafe. The caller closes fd, which releases the lock.
@(private)
lock_store :: proc(dir: posix.FD) -> (fd: posix.FD, ok: bool, err: nc.Error) {
	name, named := cstr(STORE_LOCK)
	if !named {
		return -1, false, .Out_Of_Memory
	}
	fd = posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		#partial switch posix.errno() {
		case .ENOENT, .ELOOP: return -1, false, .None
		}
		return -1, false, .Io
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		posix.close(fd)
		return -1, false, .Io
	}
	if !private_file(st) {
		posix.close(fd)
		return -1, false, .None
	}
	LOCK_SHARED_NONBLOCKING :: 1 | 4
	for _ in 0 ..< 2000 {
		if nodecatalog_flock(i32(fd), LOCK_SHARED_NONBLOCKING) == 0 {
			return fd, true, .None
		}
		e := posix.errno()
		if e != .EWOULDBLOCK && e != .EINTR {
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	posix.close(fd)
	return -1, false, .Io
}

// The canonical spelling of base followed by /.noko/plugins, which is what the
// writer recorded in the store.
@(private)
store_spelling :: proc(base: string) -> (path: string, err: nc.Error) {
	name, ok := cstr(base)
	if !ok {
		return "", .Unsafe_Path
	}
	resolved: [posix.PATH_MAX + 1]u8
	got := posix.realpath(name, raw_data(resolved[:]))
	if got == nil {
		return "", .Io
	}
	text := string(got)
	joined, joined_error := strings.concatenate({text == "/" ? "" : text, "/.noko/plugins"})
	if joined_error != nil {
		return "", .Out_Of_Memory
	}
	return joined, .None
}

// dir is the open .noko/plugins directory and base its owner's path. Every
// enabled record contributes the workflow IDs of its actions; one bad enabled
// record fails the whole request.
@(private)
load_store :: proc(c: ^nc.Collector, dir: posix.FD, base: string, total: ^int) -> nc.Error {
	unreadable := nc.store_decision(c.request.action, true)
	spelled := store_spelling(base) or_return

	st: posix.stat_t
	if posix.fstat(dir, &st) != .OK {
		return .Io
	}
	if !owned(st) || permissions(st) != 0o700 {
		return unreadable
	}
	held, locked := lock_store(dir) or_return
	if !locked {
		return unreadable
	}
	defer posix.close(held)

	_, journaled := stat_name(dir, STORE_JOURNAL) or_return
	if journaled {
		return unreadable
	}
	index, present := stat_name(dir, STORE_INDEX) or_return
	if !present {
		return .None
	}
	if !private_file(index) {
		return unreadable
	}
	text, read := read_file(dir, STORE_INDEX, total, reg.MAX_DOCUMENT_BYTES) or_return
	if !read {
		return .Io
	}
	// The document and its records live in the request arena of `load`.
	document, status := reg.decode(text, spelled, context.allocator)
	#partial switch status {
	case .Ok:
	case .Memory: return .Out_Of_Memory
	case .Limit:  return .Limit
	case:         return unreadable
	}
	for &record in document.records {
		enabled := record.enabled
		when MUTANT == "list_disabled" {
			enabled = true
		}
		if !enabled {
			_ = nc.record_decision(true, false, false, false) or_return
			continue
		}
		load_record(c, dir, &record, total) or_return
	}
	return .None
}

// The open root of one installed or linked plugin.
@(private)
plugin_root :: proc(dir: posix.FD, record: ^reg.Record) -> (fd: posix.FD, present: bool, err: nc.Error) {
	switch record.source {
	case .Installed:
		return open_chain(dir, {"installed", record.id})
	case .Linked:
		root, found := open_root("/", false) or_return
		if !found {
			return -1, false, .Io
		}
		defer posix.close(root)
		parts, split_error := strings.split(strings.trim(record.root_path, "/"), "/")
		if split_error != nil {
			return -1, false, .Out_Of_Memory
		}
		return open_chain(root, parts)
	}
	return -1, false, .None
}

// The manifest of one enabled record. A missing root or file and a path through
// a link are reported as not present, which makes the record stale.
@(private)
read_manifest :: proc(dir: posix.FD, record: ^reg.Record, total: ^int) -> (text: string, present: bool, err: nc.Error) {
	root, found, failure := plugin_root(dir, record)
	if failure == .Unsafe_Path {
		return "", false, .None
	}
	if failure != .None || !found {
		return "", false, failure
	}
	defer posix.close(root)
	text, present, err = read_file(root, PLUGIN_MANIFEST, total)
	if err == .Unsafe_Path {
		return "", false, .None
	}
	return
}

@(private)
load_record :: proc(c: ^nc.Collector, dir: posix.FD, record: ^reg.Record, total: ^int) -> nc.Error {
	text, present := read_manifest(dir, record, total) or_return
	stale := !present
	if present {
		digest: [64]u8
		matches := reg.digest_hex(transmute([]u8)text, &digest) == record.digest
		when MUTANT == "skip_record_digest" {
			matches = true
		}
		stale = !matches
	}
	admitted := false
	manifest: px.Manifest
	// The manifest owns its own arena. A refused parse leaves it empty.
	defer px.destroy_manifest(&manifest)
	if !stale {
		parsed: bool
		manifest, parsed = px.parse_manifest(text)
		if parsed {
			admitted = manifest.id == record.id
		} else {
			// The data-only manifests of `noko plugin install` contribute no ID.
			id, status := reg.inspect_manifest(transmute([]u8)text)
			admitted = status == .Ok && id == record.id
		}
	}
	contribute := nc.record_decision(true, stale, true, admitted) or_return
	if !contribute {
		return .None
	}
	for action in manifest.actions {
		for id in action.workflow_ids {
			if !nc.add(c, id, .Store) {
				return c.error
			}
		}
	}
	return .None
}
