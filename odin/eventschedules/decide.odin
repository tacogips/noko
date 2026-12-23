package eventschedules

// Ordered selection, cancel, admission and commit decisions.

// True when a listing or a lookup of id includes this source.
selected :: proc "contextless" (source: Source, id: string, has_id: bool) -> bool {
	return source.kind == .Cron && (!has_id || source.id == id)
}

// The one cron source with exactly this id. Other kinds are not schedules.
cron_index :: proc "contextless" (sources: []Source, id: string) -> (int, bool) {
	for source, i in sources {
		if selected(source, id, true) {
			return i, true
		}
	}
	return -1, false
}

// The row of one cron source at one observed second.
row_of :: proc(source: Source, now: i64) -> (row: Row, ok: bool) {
	schedule := parse(source.schedule) or_return
	second, found, representable := next_fire(schedule, source.paused, now)
	if !representable {
		return {}, false
	}
	return Row{id = source.id, schedule = source.schedule, paused = source.paused, overlap = source.overlap, has_next = found, next = second}, true
}

Cancel :: enum u8 {
	Not_Found,
	Pause,
	Already_Paused,
}

cancel_decide :: proc "contextless" (sources: []Source, id: string) -> (Cancel, int) {
	index, found := cron_index(sources, id)
	if !found {
		return .Not_Found, -1
	}
	if sources[index].paused {
		return .Already_Paused, index
	}
	return .Pause, index
}

// True when after equals before except that target became paused.
only_pause_changed :: proc(before, after: []Source, target: int) -> bool {
	if len(before) != len(after) || target < 0 || target >= len(before) || !after[target].paused {
		return false
	}
	for old, i in before {
		now := after[i]
		same := old.kind == now.kind && old.id == now.id && old.schedule == now.schedule && old.overlap == now.overlap && old.has_overlap == now.has_overlap
		same = same && old.fetch_uuid == now.fetch_uuid && old.plugin == now.plugin && old.hook == now.hook && len(old.env) == len(now.env)
		if !same || (i != target && old.paused != now.paused) {
			return false
		}
	}
	return true
}

// Observed metadata of an open descriptor. mode holds permission bits only.
File_Meta :: struct {
	is_dir:     bool,
	is_regular: bool,
	owner:      u32,
	caller:     u32,
	mode:       u32,
	links:      u64,
}

root_admitted :: proc "contextless" (m: File_Meta) -> bool {
	return m.is_dir && m.owner == m.caller && m.mode & 0o077 == 0 && m.mode & 0o700 == 0o700
}

file_admitted :: proc "contextless" (m: File_Meta) -> bool {
	return m.is_regular && m.owner == m.caller && m.mode & 0o077 == 0 && m.mode & 0o400 != 0 && m.links == 1
}

// The stale snapshot defence applied immediately before the rename.
snapshot_current :: proc "contextless" (same_root, same_file, admitted, same_bytes: bool) -> bool {
	return same_root && same_file && admitted && same_bytes
}

Commit :: enum u8 {
	Refused, // nothing changed
	Durable,
	Durability_Unknown, // renamed, directory sync failed
}

commit_outcome :: proc "contextless" (renamed, directory_synced: bool) -> Commit {
	if !renamed {
		return .Refused
	}
	return .Durable if directory_synced else .Durability_Unknown
}
