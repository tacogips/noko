// Package definitioncli holds the pure parts of the `noko workflow definition`,
// `workflow versions` and `workflow version` commands: the history selection
// decision, the argument grammar, ordered JSON, the strict patch and the diff.
// It owns no storage, file or transport.
package definitioncli

// One content revision of one owner. Sequences rise with every append of an
// owner. A revision that left the history stays owned but is not listed.
Row :: struct {
	owner:    string,
	sequence: i64,
	listed:   bool,
}

// Listed admits history members only. Owned also admits a verified historical
// content revision, which never becomes listed again through this lookup.
Scope :: enum u8 {
	Listed,
	Owned,
}

// Built only by the gate to prove that replay detects a lost ownership check.
@(private)
MUTANT :: #config(DEFINITION_CLI_MUTANT, "")

@(private)
owned_by :: proc "contextless" (row: Row, owner: string) -> bool {
	when MUTANT == "foreign_owner" {
		return true
	} else {
		return row.owner == owner
	}
}

// Index of the selected member of exactly this owner. The newest rows are the
// likeliest, so the search runs backward.
find :: proc "contextless" (rows: []Row, owner: string, sequence: i64, scope: Scope) -> (int, bool) {
	for i := len(rows) - 1; i >= 0; i -= 1 {
		row := rows[i]
		if row.sequence == sequence && owned_by(row, owner) && (scope == .Owned || row.listed) {
			return i, true
		}
	}
	return 0, false
}

// Append one content revision after the cursor. The redo suffix of this owner
// leaves the history. Every other key keeps its state. A sequence that does
// not rise is refused and changes nothing. Rows of one owner ascend.
push :: proc(rows: ^[dynamic]Row, owner: string, cursor, sequence: i64) -> bool {
	if sequence <= cursor || cursor < 0 {
		return false
	}
	for i := len(rows) - 1; i >= 0; i -= 1 {
		if rows[i].owner == owner {
			if rows[i].sequence >= sequence {
				return false
			}
			break
		}
	}
	if _, err := append(rows, Row{owner, sequence, true}); err != nil {
		return false
	}
	for i := len(rows) - 2; i >= 0; i -= 1 {
		if rows[i].owner != owner {
			continue
		}
		if rows[i].sequence <= cursor {
			break
		}
		rows[i].listed = false
	}
	return true
}

// Remove one listed member of this owner from the history.
unlist :: proc "contextless" (rows: []Row, owner: string, sequence: i64) -> bool {
	i, ok := find(rows, owner, sequence, .Listed)
	if ok {
		rows[i].listed = false
	}
	return ok
}

// Newest first listed sequences of one owner. before is exclusive and zero
// means from the newest. An unknown cursor is not found. out bounds the page.
page :: proc "contextless" (rows: []Row, owner: string, before: i64, out: []i64) -> (count: int, found: bool) {
	found = before == 0
	for i := len(rows) - 1; i >= 0; i -= 1 {
		row := rows[i]
		if !row.listed || row.owner != owner {
			continue
		}
		if !found {
			found = row.sequence == before
			continue
		}
		if count == len(out) {
			break
		}
		out[count] = row.sequence
		count += 1
	}
	return
}

// Version IDs are canonical unsigned decimals without a leading zero.
parse_version :: proc "contextless" (text: string) -> (i64, bool) {
	if len(text) == 0 || len(text) > 18 || text[0] == '0' {
		return 0, false
	}
	n: i64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + i64(c - '0')
	}
	return n, true
}
