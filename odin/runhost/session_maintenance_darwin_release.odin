#+build darwin
package runhost

import sd "../sessiondirectory"
import st "../runstore"
import "core:sys/posix"

@(private)
Maint_Release_Site :: enum {
	Walk_Parent, Walk_Rejected_Child, Walk_Unwind, Named_Refused,
	Recheck, Discovery, Rejected_Root, Prune_Binding, Artifact_Root, Store_Root,
	Tree_Refused, Tree_Scan, Tree_Child, Staged, Preflight, Marker, Scan_Refused, Scan,
}

@(private)
Maint_Recovery_Cut :: enum {None, Before_Selection, After_Selection}

when ODIN_TEST {
	@(private)
	Maint_Probe :: struct {
		// lifetime: the synchronous test invocation owns this observation.
		raw: ^Maint_Raw_Release,
		recovery: ^Maint_Recovery_Probe,
		refuse_stream: Maybe(Maint_Release_Site),
	}
	@(private)
	Maint_Raw_Release :: struct {
		calls: [Maint_Release_Site]int,
		site: Maint_Release_Site,
		at, hits: int,
		native_failures: int,
	}
	@(private)
	Maint_Recovery_Probe :: struct {
		id: u64,
		cut: Maint_Recovery_Cut,
		calls: int,
	}
} else {
	@(private)
	Maint_Probe :: struct {}
}

@(private)
maint_recovery_cut :: proc(m: ^Maint, id: u64) -> Maint_Recovery_Cut {
	when ODIN_TEST {
		if p := m.probe.recovery; p != nil && p.id == id {
			p.calls += 1
			return p.cut
		}
	}
	return .None
}

@(private)
maint_note_release :: proc(m: ^Maint, site: Maint_Release_Site, closed: bool) -> bool {
	result := closed
	when ODIN_TEST {
		if raw := m.probe.raw; raw != nil {
			raw.calls[site] += 1
			if !closed {raw.native_failures += 1}
			if site == raw.site && raw.calls[site] == raw.at {
				raw.hits += 1
				count := st.Release_Count{fail_at = 1}
				result = st.release_result({count = &count}, closed)
			}
		}
	}
	if !result {m.release_failed = true}
	return result
}

@(private)
maint_close :: proc(m: ^Maint, site: Maint_Release_Site, fd: i32) -> bool {
	if fd < 0 {return true}
	slot := fd
	return maint_note_release(m, site, release_slot({}, &slot))
}

@(private)
maint_directory_release :: proc(ctx: rawptr, site: Directory_Release_Site, closed: bool) -> bool {
	m := (^Maint)(ctx)
	mapped: Maint_Release_Site
	switch site {
	case .Walk_Parent: mapped = .Walk_Parent
	case .Walk_Unwind: mapped = .Walk_Unwind
	case .Walk_Rejected_Child: mapped = .Walk_Rejected_Child
	case .Named_Refused: mapped = .Named_Refused
	}
	ok := maint_note_release(m, mapped, closed)
	if site == .Walk_Parent && !ok {m.walk_release_stopped = true}
	return ok
}

@(private)
maint_walk_root :: proc(m: ^Maint, path: string) -> (i32, u64, u64, st.Reason) {
	m.walk_release_stopped = false
	return walk_root_observed(path, {}, {m, maint_directory_release})
}

@(private)
maint_open_dir :: proc(m: ^Maint, parent: i32, name: string) -> (i32, st.Reason) {
	return open_named_dir_observed(parent, name, {m, maint_directory_release})
}

@(private)
maint_stream_refused :: proc(m: ^Maint, site: Maint_Release_Site) -> bool {
	when ODIN_TEST {
		want, inject := m.probe.refuse_stream.?
		return inject && want == site
	}
	return false
}

@(private)
maint_scan :: proc(m: ^Maint, root_fd: i32, set: ^Directory_Set) -> sd.Reason {
	set^ = {}
	fd := sys_openat(posix.FD(root_fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return .Unavailable}
	stream: posix.DIR
	if !maint_stream_refused(m, .Scan_Refused) {
		note_scan(i32(fd))
		stream = posix.fdopendir(fd)
	}
	if stream == nil {
		_ = maint_close(m, .Scan_Refused, i32(fd))
		return .Unavailable
	}
	reason := maint_scan_entries(stream, set)
	_ = maint_note_release(m, .Scan, posix.closedir(stream) == .OK)
	return reason
}

@(private)
maint_scan_entries :: proc(stream: posix.DIR, set: ^Directory_Set) -> sd.Reason {
	entries := 0
	for {
		rh_errno()^ = 0
		item := posix.readdir(stream)
		if item == nil {
			if rh_errno()^ != 0 {return .Unavailable}
			break
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		entries += 1
		if entries > SESSION_DIRECTORY_MAX_ENTRIES {return .Capacity}
		id, kind, ok := directory_entry(leaf)
		if !ok {return .Unavailable}
		if kind == 0 {continue}
		if r := directory_add(set, id, kind); r != .None {return r}
	}
	for i in 0 ..< set.count {
		if set.seen[i] != 3 {return .Unavailable}
	}
	return .None
}
