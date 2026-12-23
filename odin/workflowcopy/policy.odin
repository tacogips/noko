// Pure policy of `noko workflow checkout` and `noko workflow create`. See
// docs/migration/noko-workflow-new-and-checkout.md. The package takes values and
// borrowed bytes. It opens nothing, reads no catalog and starts nothing.
package workflowcopy

// The one file of an exported bundle. The catalog exposes no other durable file.
BUNDLE_FILE :: "workflow.json"
MAX_PATH_BYTES :: 1024
MAX_COMPONENT_BYTES :: 255

Verb :: enum u8 {Checkout, Create}
Scope :: enum u8 {Auto, Project, User}
Scope_Result :: enum u8 {Ok, Unsupported_User, Unbound_Project}

// The catalog binds one project. A user scope has no durable visibility yet.
admit_scope :: proc(scope: Scope, project_bound: bool) -> Scope_Result {
	switch scope {
	case .Auto:
		return .Ok
	case .Project:
		if !project_bound {return .Unbound_Project}
		return .Ok
	case .User:
		return .Unsupported_User
	}
	return .Unsupported_User
}

// The exact identity of one catalog revision. The ID borrows caller storage.
Evidence :: struct {
	authority:          [16]u8,
	id:                 string,
	sequence, commit:   i64,
	revision, instance: [32]u8,
}

// Two complete observations of the same revision. A restore to identical bytes
// changes the sequence and therefore does not match.
same_evidence :: proc(a, b: Evidence) -> bool {
	if a.authority == ([16]u8{}) || a.id == "" || a.sequence <= 0 || a.commit <= 0 {return false}
	return a.authority == b.authority && a.id == b.id && a.sequence == b.sequence &&
		a.commit == b.commit && a.revision == b.revision && a.instance == b.instance
}

// Only creation under a different name renames the root identifier.
output_id :: proc(verb: Verb, source_id, name: string) -> string {
	if verb == .Create && name != source_id {return name}
	return source_id
}

Entry_Kind :: enum u8 {File, Directory, Other}

Entry :: struct {
	path:       string,
	kind:       Entry_Kind,
	executable: bool,
	bytes:      []u8,
}

// Both trees are sorted by path without repeats. Every field and byte matches.
same_tree :: proc(a, b: []Entry) -> bool {
	if len(a) != len(b) {return false}
	for left, i in a {
		right := b[i]
		if i > 0 && (a[i - 1].path >= left.path || b[i - 1].path >= right.path) {return false}
		if left.path != right.path || left.kind != right.kind || left.executable != right.executable {return false}
		if string(left.bytes) != string(right.bytes) {return false}
	}
	return true
}

Target :: enum u8 {Absent, Owned, Foreign}
Decision :: enum u8 {Stale, Exists, Foreign, Create, Replace}

// The single permission to write. Overwrite never admits a foreign target.
decide :: proc(selected, head: Evidence, target: Target, overwrite: bool) -> Decision {
	if !same_evidence(selected, head) {return .Stale}
	switch target {
	case .Absent:
		return .Create
	case .Owned:
		if !overwrite {return .Exists}
		return .Replace
	case .Foreign:
		if !overwrite {return .Exists}
		return .Foreign
	}
	return .Foreign
}

authorizes :: proc(d: Decision) -> bool {
	return d == .Create || d == .Replace
}

// Every binding observed again immediately before the publishing rename.
Gate :: struct {
	fence, parent, leaf, inventory, stage: bool,
}

may_publish :: proc(g: Gate) -> bool {
	return g.fence && g.parent && g.leaf && g.inventory && g.stage
}

Recovery :: enum u8 {Unchanged, Withdraw_New, Exchange_Back, Report_Committed, Keep_Both}

// The action after a failure. An entry that this run did not publish is never moved.
recover :: proc(published, committed, exchanged, leaf_is_new, displaced_is_old: bool) -> Recovery {
	if !published {return .Unchanged}
	if committed {return .Report_Committed}
	if !leaf_is_new {return .Keep_Both}
	if !exchanged {return .Withdraw_New}
	if !displaced_is_old {return .Keep_Both}
	return .Exchange_Back
}

// An absolute path of plain components. No empty, dot or parent component.
valid_destination :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > MAX_PATH_BYTES || path[0] != '/' {return false}
	start := 1
	for i := 1; i <= len(path); i += 1 {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 || path[i] == '\\' {return false}
			continue
		}
		part := path[start:i]
		if len(part) == 0 || len(part) > MAX_COMPONENT_BYTES || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

// Parent and leaf of a valid destination. The root has no leaf.
split_destination :: proc(path: string) -> (parent, leaf: string, ok: bool) {
	if !valid_destination(path) {return "", "", false}
	cut := len(path) - 1
	for path[cut] != '/' {cut -= 1}
	if cut == 0 {return "/", path[1:], true}
	return path[:cut], path[cut + 1:], true
}
