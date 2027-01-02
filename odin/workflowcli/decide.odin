// Visibility, filtering and mutation admission. Pure and total. The guard order
// here is the one proofs/WorkflowCli.lean proves and workflowcli.qnt walks.
package workflowcli

// The scope a package record was installed in. None is never visible.
Package_Scope :: enum u8 {
	None,
	User,
	Project,
}

// Facts about one stored record. Strings are borrowed.
Record_Meta :: struct {
	id:                string,
	present:           bool,
	live:              bool,
	own_authority:     bool,
	source_kind:       Source_Kind,
	source_scope:      Package_Scope,
	source_store_root: string,
	source_package:    string,
	user_owned:        bool,
	claimed:           bool,
	active:            bool,
	revision:          i64,
	description:       string,
	has_description:   bool,
}

Caller_Context :: struct {
	read, source, author, delete: bool,
	project_store_root:           string,
}

@(private)
present_record :: proc "contextless" (record: Record_Meta) -> bool {
	return record.present && record.live && record.own_authority
}

is_visible :: proc "contextless" (record: Record_Meta, scope: Scope, caller: Caller_Context) -> bool {
	if !present_record(record) {
		return false
	}
	if record.source_kind == .User {
		return scope == .Auto
	}
	switch record.source_scope {
	case .User:
		return scope == .Auto || scope == .User
	case .Project:
		return (scope == .Auto || scope == .Project) && record.source_store_root != "" &&
			record.source_store_root == caller.project_store_root
	case .None:
	}
	return false
}

@(private)
lower :: proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if c >= 'A' && c <= 'Z' else c
}

// ASCII case-insensitive substring.
@(private)
contains_folded :: proc "contextless" (text, part: string) -> bool {
	if len(part) > len(text) {
		return false
	}
	search: for start in 0 ..= len(text) - len(part) {
		for i in 0 ..< len(part) {
			if lower(text[start + i]) != lower(part[i]) {
				continue search
			}
		}
		return true
	}
	return false
}

@(private)
contains_exact :: proc "contextless" (text, part: string) -> bool {
	if len(part) > len(text) {
		return false
	}
	for start in 0 ..= len(text) - len(part) {
		if text[start:start + len(part)] == part {
			return true
		}
	}
	return false
}

matches_list_filter :: proc "contextless" (record: Record_Meta, request: Request, caller: Caller_Context) -> bool {
	if !caller.read || (request.has_description && !caller.source) {
		return false
	}
	if !is_visible(record, request.scope, caller) {
		return false
	}
	if request.has_source && record.source_kind != request.source {
		return false
	}
	if request.has_package && record.source_package != request.package_name {
		return false
	}
	switch request.activation {
	case .Any:
	case .Active:
		if !record.active {
			return false
		}
	case .Deactivated:
		if record.active {
			return false
		}
	}
	if request.has_query && !contains_folded(record.id, request.query) {
		return false
	}
	if request.has_description &&
	   (!record.has_description || !contains_exact(record.description, request.description)) {
		return false
	}
	return true
}

// Deactivated records stay readable. Hidden records are masked as missing.
decide_show :: proc "contextless" (record: Record_Meta, scope: Scope, caller: Caller_Context) -> Refusal {
	if !caller.read || !caller.source {
		return .Forbidden
	}
	if !is_visible(record, scope, caller) {
		return .Missing
	}
	return .None
}

@(private)
user_mutable :: proc "contextless" (record: Record_Meta) -> bool {
	return record.source_kind == .User && record.user_owned && !record.claimed
}

decide_update :: proc "contextless" (record: Record_Meta, request: Request, authored_id: string, caller: Caller_Context) -> Refusal {
	if !caller.read || !caller.source || !caller.author {
		return .Forbidden
	}
	if authored_id != request.id {
		return .Id_Mismatch
	}
	if !present_record(record) {
		return .Missing
	}
	if !user_mutable(record) {
		return .Ownership
	}
	if request.has_expected_revision && request.expected_revision != record.revision {
		return .Stale_Revision
	}
	return .None
}

decide_delete :: proc "contextless" (record: Record_Meta, caller: Caller_Context) -> Refusal {
	if !caller.read || !caller.delete {
		return .Forbidden
	}
	if !present_record(record) {
		return .Missing
	}
	if !user_mutable(record) {
		return .Ownership
	}
	return .None
}
