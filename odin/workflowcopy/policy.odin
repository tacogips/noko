// Pure policy of `noko workflow checkout` and `noko workflow create`. See
// docs/migration/noko-workflow-new-and-checkout.md. The package takes values and
// borrowed bytes. It opens nothing, reads no catalog and starts nothing.
package workflowcopy

// The root definition of an exported bundle.
BUNDLE_FILE :: "workflow.json"
MAX_PATH_BYTES :: 1024
MAX_COMPONENT_BYTES :: 255

Verb :: enum u8 {Checkout, Create}
Scope :: enum u8 {Auto, Project, User}
Scope_Result :: enum u8 {Ok, Unsupported_User, Unbound_Project}

// Scope admission for the project-only catalog path.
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

MAX_TREE_ENTRIES :: 512
MAX_TREE_DEPTH :: 32
MAX_TREE_PATH :: 4096
BUNDLE_MAGIC :: "noko-bundle-1"
BUNDLE_FRAME_BYTES :: 100

valid_component :: proc(part: string) -> bool {
	if len(part) < 1 || len(part) > MAX_COMPONENT_BYTES || part == "." || part == ".." {return false}
	for c in transmute([]u8)part {
		if c < 32 || c > 126 || c == '/' || c == '\\' {return false}
	}
	return true
}

// The offset of the basename, zero for a root entry.
basename_offset :: proc(path: string) -> int {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' {return i + 1}
	}
	return 0
}

valid_tree_path :: proc(path: string) -> bool {
	if len(path) > MAX_TREE_PATH {return false}
	start, depth := 0, 0
	for i in 0 ..= len(path) {
		if i < len(path) && path[i] != '/' {continue}
		depth += 1
		if depth > MAX_TREE_DEPTH || !valid_component(path[start:i]) {return false}
		start = i + 1
	}
	return true
}

@(private)
fold_equal :: proc(a, b: string) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {x += 32}
		if y >= 'A' && y <= 'Z' {y += 32}
		if x != y {return false}
	}
	return true
}

// Checks the canonical order and explicit ancestry. Returns the body size
// with bounded arithmetic. The caller accounts for the keyed frame or legacy file.
tree_body_size :: proc(tree: []Entry) -> (int, bool) {
	if len(tree) < 1 || len(tree) > MAX_TREE_ENTRIES {return 0, false}
	size := len(BUNDLE_MAGIC) + 4
	for e, i in tree {
		if !valid_tree_path(e.path) || (i > 0 && tree[i - 1].path >= e.path) {return 0, false}
		base := basename_offset(e.path)
		parent := base == 0
		for previous in tree[:i] {
			if fold_equal(previous.path, e.path) {return 0, false}
			if base > 0 && previous.path == e.path[:base - 1] && previous.kind == .Directory {parent = true}
		}
		if !parent {return 0, false}
		charge := 10 + len(e.path)
		switch e.kind {
		case .File:
			if len(e.bytes) > MAX_DEFINITION_BYTES {return 0, false}
			charge += 32 + len(e.bytes)
		case .Directory:
			if e.executable || len(e.bytes) != 0 {return 0, false}
		case .Other:
			return 0, false
		}
		// A legacy singleton can use the full file budget.
		if charge > MAX_DEFINITION_BYTES + MAX_TREE_PATH + 64 - size {return 0, false}
		size += charge
	}
	return size, true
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

// Unbound carries no observation. Absent is negative evidence from a verified
// authority. Invalid can never participate in a successful auto decision.
Visibility :: enum u8 {Invalid, Unbound, Absent, Live}
Origin :: enum u8 {None, Project, User}
Resolve_Result :: enum u8 {Invalid, Missing, Ambiguous, Selected}

resolve_source :: proc(scope: Scope, project, user: Visibility) -> (Origin, Resolve_Result) {
 switch scope {
 case .Project:
  if project == .Live {return .Project, .Selected}
  if project == .Absent {return .None, .Missing}
 case .User:
  if user == .Live {return .User, .Selected}
  if user == .Absent {return .None, .Missing}
 case .Auto:
  if project == .Invalid || user == .Invalid {return .None, .Invalid}
  if project == .Live && user == .Live {return .None, .Ambiguous}
  if project == .Live {return .Project, .Selected}
  if user == .Live {return .User, .Selected}
  return .None, .Missing
 }
 return .None, .Invalid
}
