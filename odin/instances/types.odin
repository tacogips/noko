// Package instances authors named workflow instances in one private,
// operator-selected store (docs/migration/noko-instances-graphql.md). The CLI
// and the GraphQL adapter call `execute` and nothing else. It never runs a
// workflow or launches a provider.
package instances

import "core:encoding/json"
import "core:mem"
import d "decision"

Scope :: d.Scope
Workflow_Scope :: d.Workflow_Scope
Env :: d.Env
Env_Var :: d.Env_Var
Expectation :: d.Expectation

// The pinned root identity. The first transaction fills an empty one.
Root_Pin :: struct {
	device, inode: u64,
}

// Fresh admission of an authorized source, called under the writer lock. The
// caller keeps the selected source stable until execute returns.
Admission_Proc :: #type proc(ctx: rawptr, workflow: string, selector: Workflow_Scope) -> (Binding, Error)

// Iterate the stored environment from at = 0. Public projections use names only.
env_next :: proc "contextless" (env: ^Env, at: ^int) -> (Env_Var, bool) {
	return d.env_next(env, at)
}

workflow_scope_names := [Workflow_Scope]string {
	.Auto    = "auto",
	.User    = "user",
	.Project = "project",
}

// The stored definition members beside the immutable binding.
Stored_Meta :: struct {
	label:         Text, // empty when never given
	workflow_scope: Workflow_Scope,
	env:            Env,
}

Verb :: enum u8 {
	Create,
	Show,
	List,
	Update,
	Remove,
}

// The operator-selected authority. A request never changes any of the three.
Target :: struct {
	root:    string,
	profile: string,
	scope:   Scope,
}

// Strings are borrowed until execute returns.
Operation :: struct {
	verb:         Verb,
	identity:     string,
	workflow:     string, // Create operand, List filter
	display_name: string,
	definition:   string, // Create only, chosen by the operator
	after:        string, // List cursor
	limit:        int, // List page size when has_limit
	has_limit:    bool,
	has_workflow: bool,
	has_after:    bool,
	expected:     u64,
	// Create omits: launch scope. Update: must equal the stored selector. Show,
	// List and Remove: a constraint on visible rows.
	workflow_scope:     Workflow_Scope,
	has_workflow_scope: bool,
	env:                []Env_Var, // Create and Update patch, borrowed
	keep_name:          bool, // structured input without displayName
	all:                bool, // List without a page bound
	expectation:        Expectation, // writes only
	// Create and Update patch of every member but the environment, borrowed and
	// already accepted by configuration_patch_ok.
	configuration:      json.Value,
	admit:              Admission_Proc, // replaces definition and permits rebinding
	admit_ctx:          rawptr,
	remove_if_idle:     bool, // desktop removal checks all reservations under the writer
	pin:                ^Root_Pin, // the store identity frozen at launch
}

Error :: enum u8 {
	None,
	Invalid_Input,
	Invalid_Definition,
	Definition_Denied,
	Workflow_Mismatch,
	Already_Exists,
	Not_Found,
	Stale,
	Limit,
	Busy,
	Unsafe,
	Corrupt,
	Unsupported,
	Resource,
	IO,
	Indeterminate,
}

// Stable reason codes shared by the CLI and GraphQL.
error_names := [Error]string {
	.None               = "None",
	.Invalid_Input      = "InvalidInput",
	.Invalid_Definition = "InvalidDefinition",
	.Definition_Denied  = "DefinitionDenied",
	.Workflow_Mismatch  = "WorkflowMismatch",
	.Already_Exists     = "AlreadyExists",
	.Not_Found          = "NotFound",
	.Stale              = "Stale",
	.Limit              = "Limit",
	.Busy               = "Busy",
	.Unsafe             = "Unsafe",
	.Corrupt            = "Corrupt",
	.Unsupported        = "Unsupported",
	.Resource           = "Resource",
	.IO                 = "IO",
	.Indeterminate      = "Indeterminate",
}

TEXT_BYTES :: 128
PAGE_LIMIT :: 32

// A bounded owned string, so a result needs one allocation.
Text :: struct {
	n: u8,
	b: [TEXT_BYTES]u8,
}

text_make :: proc "contextless" (s: string) -> (t: Text, ok: bool) {
	if len(s) > TEXT_BYTES { return {}, false }
	t.n = u8(len(s))
	for i in 0 ..< len(s) { t.b[i] = s[i] }
	return t, true
}

text_string :: proc "contextless" (t: ^Text) -> string {
	return string(t.b[:t.n])
}

// The immutable definition identity needed for a future dispatch.
Binding :: struct {
	workflow: Text,
	revision: [32]u8,
	instance: [32]u8,
}

Instance :: struct {
	identity:     Text,
	profile:      Text,
	scope:        Scope,
	binding:      Binding,
	display_name:   Text,
	revision:       u64,
	workflow_scope: Workflow_Scope,
	env:            Env, // private values
}

// Public key names of one stored document.
Item_Keys :: struct {
	defaults, patches: Key_Names,
}

// Owned by the caller. Release exactly once with result_release. On an error
// items is empty. removed carries identity and revision. A Not_Found answer to
// Show carries the tombstone revision of a deleted key, otherwise zero.
Result :: struct {
	allocator: mem.Allocator,
	error:     Error,
	items:     []Instance,
	keys:      []Item_Keys, // parallel to items when documents exist, else nil
	has_more:  bool,
	removed:   bool,
	identity:  Text,
	revision:  u64,
}

result_release :: proc(r: ^Result) {
	if r.items != nil { delete(r.items, r.allocator) }
	if r.keys != nil { delete(r.keys, r.allocator) }
	r^ = {}
}

@(private)
all_hex :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

@(private)
name_byte :: proc "contextless" (c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		return true
	}
	return false
}

// Profile, identity and workflow names. A bearer-shaped string is refused.
public_id :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > TEXT_BYTES || s == "." || s == ".." { return false }
	for i in 0 ..< len(s) {
		if !name_byte(s[i]) { return false }
	}
	return !(len(s) == 64 && all_hex(s))
}

// Public display labels allow internal spaces only.
public_label :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > TEXT_BYTES || s[0] == ' ' || s[len(s) - 1] == ' ' { return false }
	for i in 0 ..< len(s) {
		if !name_byte(s[i]) && s[i] != ' ' { return false }
	}
	return !(len(s) == 64 && all_hex(s))
}

// A canonical decimal revision without sign or leading zeros.
parse_revision :: proc "contextless" (s: string) -> (u64, bool) {
	if len(s) < 1 || len(s) > 19 || (len(s) > 1 && s[0] == '0') { return 0, false }
	v: u64
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' { return 0, false }
		digit := u64(s[i] - '0')
		if v > (d.MAX_REVISION - digit) / 10 { return 0, false }
		v = v * 10 + digit
	}
	return v, true
}

// An absolute path of ordinary components. No traversal, empty or dot parts.
path_ok :: proc "contextless" (p: string) -> bool {
	if len(p) < 2 || len(p) > 1023 || p[0] != '/' || p[len(p) - 1] == '/' { return false }
	start := 1
	for i in 1 ..= len(p) {
		if i < len(p) {
			if p[i] == 0 { return false }
			if p[i] != '/' { continue }
		}
		part := p[start:i]
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." { return false }
		start = i + 1
	}
	return true
}

// Syntax of one operation. Nothing is opened or read here.
operation_ok :: proc "contextless" (op: Operation) -> bool {
	identity := public_id(op.identity)
	writes := op.verb == .Create || op.verb == .Update
	if op.configuration != nil && !writes { return false }
	if op.remove_if_idle && op.verb != .Remove { return false }
	if op.expectation == .Implicit && !writes && op.verb != .Remove { return false }
	if !d.env_patch_ok(op.env) || (len(op.env) > 0 && op.verb != .Create && op.verb != .Update) { return false }
	label := op.display_name == "" if op.keep_name else public_label(op.display_name)
	switch op.verb {
	case .Create:
		return identity && public_id(op.workflow) && label && (op.admit != nil || path_ok(op.definition)) && op.expected <= d.MAX_REVISION
	case .Show:
		return identity
	case .List:
		if op.has_workflow && !public_id(op.workflow) { return false }
		if op.has_after && !public_id(op.after) { return false }
		return !op.has_limit || (op.limit >= 1 && op.limit <= PAGE_LIMIT)
	case .Update:
		return identity && label && (!op.has_workflow || public_id(op.workflow)) && op.expected <= d.MAX_REVISION
	case .Remove:
		return identity && op.expected <= d.MAX_REVISION
	}
	return false
}
