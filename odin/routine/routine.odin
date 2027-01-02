// Package routine holds the pure decisions of the local routine registry.
//
// It has no clock, store, transport or command parsing. Every function is a
// total decision over values the caller supplies. Strings in a Record are
// borrowed from the caller. See docs/migration/noko-routine-graphql.md.
package routine

import "core:unicode/utf8"

// Verification only. Each named value plants one defect that the replay must
// reject. Production builds leave it empty.
MUTANT :: #config(ROUTINE_MUTANT, "")

ID_BYTES :: 32
REQUEST_BYTES :: 32
NAME_MAX :: 256
TEXT_MAX :: 4096
WORKFLOW_MAX :: 128
OWNER_MAX :: 128
LIST_MAX :: 1000

Status :: enum u8 {
	Active,
	Disabled,
	Completed,
}

// None is the cleared override. It behaves like Skip.
Policy :: enum u8 {
	None,
	Skip,
	Cancel_Running,
	Queue,
	Concurrent,
}

Action :: enum u8 {
	Create,
	Set_Status,
	Set_Overlap,
	Complete,
	Delete,
}

// The single error vocabulary of the decisions and the store.
Error :: enum u8 {
	None,
	Invalid,
	Missing,
	Stale,
	Transition,
	Unapproved,
	Exhausted,
	Time,
	Request_Conflict,
	Busy,
	Unsafe,
	Corrupt,
	Missing_Store,
	Storage,
	Unknown,
	Out_Of_Memory,
}

// The authority of one authenticated caller. None grants nothing.
Scope :: enum u8 {
	None,
	Read,
	Operate,
	Admin,
}

Admission :: enum u8 {
	Allow,
	Unauthenticated,
	Scope_Insufficient,
	Grant_Mismatch,
}

// One request is admitted only for an authenticated identity whose scope covers
// the need and whose launch grant matches. Admin authorizes nothing by itself.
admit :: proc "contextless" (authenticated: bool, have, need: Scope, granted: bool) -> Admission {
	if !authenticated { return .Unauthenticated }
	enough := need != .None && have >= need
	when MUTANT == "scope" { enough = have != .None }
	if !enough { return .Scope_Insufficient }
	return .Allow if granted else .Grant_Mismatch
}

// Ordinary callers see only their own rows. Admin crosses owners and never
// changes the stored owner. An anonymous actor sees nothing.
visible :: proc "contextless" (row_owner, actor: string, admin: bool) -> bool {
	same := row_owner == actor
	when MUTANT == "owner" { same = true }
	return actor != "" && (admin || same)
}

// Optional caller text of one routine. It is stored and reported and never
// interpreted. The only accepted time zone is UTC.
Metadata :: struct {
	instruction, timezone, bot_id:             string,
	has_instruction, has_timezone, has_bot_id: bool,
}

metadata_present :: proc "contextless" (m: Metadata) -> bool {
	return m.has_instruction || m.has_timezone || m.has_bot_id
}

metadata_valid :: proc(m: Metadata) -> bool {
	if m.has_instruction { if !text_valid(m.instruction, TEXT_MAX, false) { return false } } else if m.instruction != "" { return false }
	if m.has_timezone { if m.timezone != "UTC" { return false } } else if m.timezone != "" { return false }
	if m.has_bot_id { if !text_valid(m.bot_id, NAME_MAX, true) { return false } } else if m.bot_id != "" { return false }
	return true
}

// The catalog selection a routine was admitted against.
Link :: struct {
	authority: [16]u8,
	sequence:  i64,
	revision:  [32]u8,
	instance:  [32]u8,
}

Record :: struct {
	owner, id, name, task, workflow: string,
	criteria, note:                  string,
	has_criteria, has_note:          bool,
	step_minutes:                    u32,
	status:                          Status,
	policy:                          Policy,
	cap:                             u32, // 0 means no cap
	created_ms, updated_ms:          i64,
	completed_ms, anchor_ms:         i64,
	revision:                        i64,
	deleted:                         bool,
	link:                            Link,
	using meta:                      Metadata,
	deactivate: bool,
	binding: Project_Binding,
}

// One normalized write. The generated ID and the sampled time are not part of
// it, so an exact retry compares equal.
Command :: struct {
	action:                Action,
	target:                string, // empty for create
	expected:              i64, // 0 for create
	name, task, workflow:  string,
	criteria, note:        string,
	has_criteria:          bool,
	has_note:              bool,
	step_minutes:          u32,
	status:                Status,
	policy:                Policy, // None clears the override
	cap:                   u32,
	authority:             [16]u8, // create only, the granted snapshot
	sequence:              i64,
	using meta:            Metadata, // create only
	mode: Completion_Mode,
	binding: Project_Binding,
	grant_id: string,
}

hex_id_valid :: proc "contextless" (s: string) -> bool {
	if len(s) != ID_BYTES { return false }
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) { return false }
	}
	return true
}

text_valid :: proc(s: string, max_bytes: int, required: bool) -> bool {
	if len(s) > max_bytes || !utf8.valid_string(s) { return false }
	blank := true
	for i in 0 ..< len(s) {
		switch s[i] {
		case 0:
			return false
		case ' ', '\t', '\n', '\r', '\v', '\f':
		case:
			blank = false
		}
	}
	return !required || !blank
}

// The catalog ID rule, restated so this package stays independent.
workflow_valid :: proc "contextless" (id: string) -> bool {
	if len(id) == 0 || len(id) > WORKFLOW_MAX { return false }
	for i in 0 ..< len(id) {
		c := id[i]
		alnum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) { return false }
		if c == '.' && i > 0 && id[i - 1] == '.' { return false }
	}
	return true
}

// Caps belong only to the matching policy. The cleared override has none.
overlap_valid :: proc "contextless" (policy: Policy, cap: u32) -> bool {
	switch policy {
	case .Queue, .Concurrent:
		return true
	case .None, .Skip, .Cancel_Running:
		return cap == 0
	}
	return false
}

// Shape of a command, checked before any receipt lookup or effect.
command_valid :: proc(c: Command) -> bool {
	switch c.mode {
	case .Ordinary:
		if c.binding != {} || c.grant_id != "" { return false }
	case .Intent:
		if c.action != .Create || !project_binding_valid(c.binding) || c.authority == {} || c.grant_id != "" { return false }
	case .Bound:
		if c.action != .Complete || c.binding != {} || !hex_id_valid(c.grant_id) ||
			!workflow_valid(c.workflow) || c.authority == {} || c.sequence < 1 ||
			(!c.has_note && c.note != "") { return false }
	case:
		return false
	}
	if c.action == .Create {
		return c.target == "" && c.expected == 0 && text_valid(c.name, NAME_MAX, true) &&
		       text_valid(c.task, TEXT_MAX, true) && workflow_valid(c.workflow) &&
		       (!c.has_criteria || text_valid(c.criteria, TEXT_MAX, false)) && !c.has_note &&
		       step_valid(c.step_minutes) && overlap_valid(c.policy, c.cap) && c.sequence > 0 && metadata_valid(c.meta)
	}
	if !hex_id_valid(c.target) || c.expected < 1 || c.meta != {} { return false }
	#partial switch c.action {
	case .Set_Status:
		return c.status != .Completed
	case .Set_Overlap:
		return overlap_valid(c.policy, c.cap)
	case .Complete:
		return !c.has_note || text_valid(c.note, TEXT_MAX, false)
	}
	return true
}

// Full validation of a stored record before it is projected.
record_valid :: proc(r: Record) -> bool {
	if len(r.owner) == 0 || !text_valid(r.owner, OWNER_MAX, true) || !hex_id_valid(r.id) { return false }
	if !text_valid(r.name, NAME_MAX, true) || !text_valid(r.task, TEXT_MAX, true) || !workflow_valid(r.workflow) { return false }
	if r.has_criteria && !text_valid(r.criteria, TEXT_MAX, false) { return false }
	if !r.has_criteria && r.criteria != "" { return false }
	if r.has_note && (r.status != .Completed || !text_valid(r.note, TEXT_MAX, false)) { return false }
	if !r.has_note && r.note != "" { return false }
	if r.deactivate {
		if r.owner != LOCAL_OWNER || !project_binding_valid(r.binding) ||
			r.link.authority == {} || r.link.sequence < 1 { return false }
	} else if r.binding != {} { return false }
	if !metadata_valid(r.meta) { return false }
	if !step_valid(r.step_minutes) || !overlap_valid(r.policy, r.cap) || r.revision < 1 { return false }
	if !time_valid(r.created_ms) || !time_valid(r.updated_ms) || !time_valid(r.anchor_ms) { return false }
	if r.updated_ms < r.created_ms || r.anchor_ms < r.created_ms || r.anchor_ms > r.updated_ms { return false }
	if r.status != .Completed { return r.completed_ms == 0 }
	// Deletion advances updated_ms past a completion it keeps.
	if r.deleted { return r.anchor_ms <= r.completed_ms && r.completed_ms <= r.updated_ms }
	return r.completed_ms == r.updated_ms
}

// The one transition function. prior is ignored for create, where id is the
// generated identity. link is the current admitted selection, or nil when the
// catalog did not admit one. A refusal returns prior unchanged.
decide :: proc(prior: Record, exists: bool, c: Command, owner, id: string, now_ms: i64, link: ^Link) -> (Record, Error) {
	if !command_valid(c) { return prior, .Invalid }
	if !time_valid(now_ms) { return prior, .Time }
	if c.action == .Create {
		if exists { return prior, .Transition }
		if link == nil || link.authority != c.authority || link.sequence != c.sequence { return prior, .Unapproved }
		next := Record {
			owner = owner, id = id, name = c.name, task = c.task, workflow = c.workflow,
			criteria = c.criteria, has_criteria = c.has_criteria,
			step_minutes = c.step_minutes, status = .Active, policy = c.policy, cap = c.cap,
			created_ms = now_ms, updated_ms = now_ms, anchor_ms = now_ms,
			revision = 1, link = link^, meta = c.meta,
			deactivate = c.mode == .Intent, binding = c.binding,
		}
		if !record_valid(next) { return prior, .Invalid }
		return next, .None
	}
	if !exists || prior.deleted || prior.owner != owner || prior.id != c.target { return prior, .Missing }
	stale := c.expected != prior.revision
	when MUTANT == "stale" { stale = c.expected > prior.revision }
	if stale { return prior, .Stale }
	if prior.revision == max(i64) { return prior, .Exhausted }
	if now_ms < prior.updated_ms { return prior, .Time }
	next := prior
	switch c.action {
	case .Create:
		return prior, .Invalid
	case .Set_Status:
		terminal := prior.status == .Completed
		when MUTANT == "reactivate" { terminal = false }
		if terminal || c.status == .Completed || c.status == prior.status { return prior, .Transition }
		if c.status == .Active {
			if link == nil || link^ != prior.link { return prior, .Unapproved }
			next.anchor_ms = now_ms
			next.completed_ms = 0
			next.note, next.has_note = "", false
		}
		next.status = c.status
	case .Set_Overlap:
		if prior.status == .Completed || (c.policy == prior.policy && c.cap == prior.cap) { return prior, .Transition }
		next.policy, next.cap = c.policy, c.cap
	case .Complete:
		if prior.deactivate != (c.mode == .Bound) { return prior, .Unapproved }
		if c.mode == .Bound && (prior.owner != LOCAL_OWNER || prior.workflow != c.workflow ||
			prior.link.authority != c.authority || prior.link.sequence != c.sequence) { return prior, .Unapproved }
		if prior.status == .Completed { return prior, .Transition }
		next.status = .Completed
		next.completed_ms = now_ms
		next.note, next.has_note = c.note, c.has_note
	case .Delete:
		next.deleted = true
	}
	next.updated_ms = now_ms
	next.revision += 1
	when MUTANT == "double" { next.revision += 1 }
	return next, .None
}

Receipt_Verdict :: enum u8 {
	Fresh,
	Replay,
	Conflict,
}

// A stored receipt answers an identical command and refuses a changed one. It
// is consulted before stale state or the live catalog head.
receipt_verdict :: proc "contextless" (found, same_command: bool) -> Receipt_Verdict {
	if !found { return .Fresh }
	return .Replay if same_command else .Conflict
}

// A transaction commits only when exactly the guarded row changed and its
// receipt was stored. Otherwise neither survives.
commit_allowed :: proc "contextless" (guarded_rows_changed: int, receipt_stored: bool) -> bool {
	when MUTANT == "rollback" { return guarded_rows_changed == 1 }
	return guarded_rows_changed == 1 && receipt_stored
}
