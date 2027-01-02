package definitionedit

// The pure selection of audit history. A stream holds validated events in
// strictly descending commit order. A selection is the first rows of one key,
// and each row says whether its selected version is in that key's live branch.

HISTORY_LIMIT :: 1000

History_Operation :: enum u8 {
	Edit,
	Undo,
	Redo,
	Retention,
	Seed,
	Restore,
	Force,
}

History_Event :: struct {
	key:               string,
	audit_id, version: i64,
	operation:         History_Operation,
}

History_Row :: struct {
	audit_id, version: i64,
	operation:         History_Operation,
	retained:          bool,
}

History_Status :: enum u8 {
	Selected,
	Invalid_Limit,
	Invalid_Branch,
	Invalid_Stream,
	Output_Too_Small,
}

// An empty branch belongs to a deleted workflow and needs index zero.
@(private = "file")
history_member :: proc "contextless" (branch: []i64, index: int, version: i64) -> bool {
	when MUTANT == "cursor_membership" {
		return len(branch) > 0 && branch[index] == version
	} else {
		for entry in branch {
			if entry == version {
				return true
			}
		}
		return false
	}
}

// Writes nothing unless the whole request and stream are valid.
select_history :: proc "contextless" (key: string, events: []History_Event, branch: []i64, index, limit: int, out: []History_Row) -> (count: int, status: History_Status) {
	if limit < 0 || limit > HISTORY_LIMIT {
		return 0, .Invalid_Limit
	}
	if len(branch) > MAX_ENTRIES || index < 0 || index >= max(len(branch), 1) {
		return 0, .Invalid_Branch
	}
	matching := 0
	previous := max(i64)
	for event in events {
		if event.audit_id <= 0 || event.audit_id >= previous || event.version <= 0 {
			return 0, .Invalid_Stream
		}
		previous = event.audit_id
		if event.key == key {
			matching += 1
		}
	}
	wanted := min(matching, limit)
	if len(out) < wanted {
		return 0, .Output_Too_Small
	}
	for event in events {
		if count == wanted {
			break
		}
		if event.key != key {
			continue
		}
		out[count] = {event.audit_id, event.version, event.operation, history_member(branch, index, event.version)}
		count += 1
	}
	return count, .Selected
}
