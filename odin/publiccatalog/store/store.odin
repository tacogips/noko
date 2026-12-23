// Durable side of the public workflow catalog. Decisions come from
// odin/publiccatalog. Every write goes through a validated odin/catalog service,
// which checks authority, layout and fences again under the writer lock.
// DELETE mode and one source consolidation are the exception. retire.odin
// commits each in its own single transaction.
// The name differs from the directory because noko also links
// odin/workboard/store and package names must be unique in one binary.
package publicstore

import "core:crypto"
import "core:mem"
import "core:strings"
import pc "../../publiccatalog"
import catalog "../../catalog"

// The two granted partitions. project is nil when no project root is mounted and
// is only ever read. Both owners and the caller outlive every call.
Catalog :: struct {
 user, project: ^catalog.Owner,
 caller: catalog.Caller,
}

// revision is empty for a list entry. definition is set only on request.
Entry :: struct {
 facts: pc.Facts,
 revision: string,
 definition: []u8,
}

Target :: struct {
 workflow_id, origin_id: string,
 scope: pc.Scope,
 has_origin: bool,
}

// An omitted expectation binds to the head observed by this call.
Expectation :: struct {
 revision: string,
 has_revision: bool,
}

@(private)
Observed :: struct {
 facts: pc.Facts,
 sequence: i64,
}

@(private)
error_code :: proc(err: catalog.Error) -> pc.Code {
 #partial switch err {
 case .None: return .None
 case .Unknown: return .Uncertain
 case .Missing: return .Workflow_Not_Found
 case .Invalid_Input, .Invalid_Input_File, .Unsupported: return .Invalid_Workflow
 case .Unauthorized: return .Forbidden
 case .Conflict, .Reserved, .Request_Conflict: return .Registry_Conflict
 case .Busy, .In_Use, .Full: return .Workflow_Registry_Unavailable
 }
 return .Registry_Io_Failure
}

@(private)
outcome_code :: proc(outcome: catalog.Registry_Outcome) -> pc.Code {
 switch outcome {
 case .Publish: return .None
 case .Forbidden: return .Forbidden
 case .Invalid: return .Invalid_Workflow
 case .Full, .Pinned: return .Workflow_Registry_Unavailable
 case .Duplicate: return .Duplicate_Workflow
 case .Missing: return .Workflow_Not_Found
 case .Reserved, .Conflict: return .Registry_Conflict
 }
 return .Registry_Io_Failure
}

@(private)
rights :: proc(caller: catalog.Caller) -> pc.Rights {
 granted: pc.Rights
 if caller.author { granted += {.Author} }
 if caller.delete { granted += {.Delete} }
 if caller.activate { granted += {.Activate} }
 if caller.deactivate { granted += {.Deactivate} }
 if caller.consolidate { granted += {.Consolidate} }
 return granted
}

// AUTHORITY/ID, the origin spelling every catalog host already uses.
@(private)
origin_of :: proc(authority: [16]u8, id: string, arena: mem.Allocator) -> (string, bool) {
 digits := "0123456789abcdef"
 text, err := make([]u8, 32 + 1 + len(id), arena)
 if err != nil { return "", false }
 for b, i in authority {
  text[2*i] = digits[int(b >> 4)]
  text[2*i+1] = digits[int(b & 15)]
 }
 text[32] = '/'
 copy(text[33:], id)
 return string(text), true
}

// AUTHORITY/ID/N.
@(private)
revision_of :: proc(origin: string, sequence: i64, arena: mem.Allocator) -> (string, bool) {
 buffer: [20]u8
 used := len(buffer)
 for value := sequence; value > 0; value /= 10 {
  used -= 1
  buffer[used] = u8('0' + value % 10)
 }
 text, err := strings.concatenate({origin, "/", string(buffer[used:])}, arena)
 return text, err == nil
}

@(private)
observe_partition :: proc(owner: ^catalog.Owner, caller: catalog.Caller, partition: pc.Partition, out: ^[dynamic]Observed, arena: mem.Allocator) -> pc.Code {
 heads, err := catalog.registry_heads(owner, caller, arena)
 if err != .None { return error_code(err) }
 for head in heads {
  origin, ok := origin_of(owner.root.authority, head.id, arena)
  if !ok { return .Registry_Io_Failure }
  facts := pc.Facts{workflow_id = head.id, origin_id = origin, partition = partition, active = head.active, mutable = partition == .User}
  if partition == .Project { facts.provenance = .Immutable }
  if _, ae := append(out, Observed{facts, head.sequence}); ae != nil { return .Registry_Io_Failure }
 }
 return .None
}

// Project entries first, then user entries, each in catalog order.
@(private)
observe :: proc(c: ^Catalog, arena: mem.Allocator) -> ([]Observed, pc.Code) {
 if c == nil || c.user == nil { return nil, .Workflow_Registry_Unavailable }
 out := make([dynamic]Observed, arena)
 if c.project != nil {
  if code := observe_partition(c.project, c.caller, .Project, &out, arena); code != .None { return nil, code }
 }
 if code := observe_partition(c.user, c.caller, .User, &out, arena); code != .None { return nil, code }
 return out[:], .None
}

@(private)
facts_of :: proc(observed: []Observed, arena: mem.Allocator) -> ([]pc.Facts, bool) {
 out, err := make([]pc.Facts, len(observed), arena)
 if err != nil { return nil, false }
 for item, i in observed { out[i] = item.facts }
 return out, true
}

@(private)
find :: proc(c: ^Catalog, target: Target, arena: mem.Allocator) -> (Observed, pc.Code) {
 observed, code := observe(c, arena)
 if code != .None { return {}, code }
 facts, ok := facts_of(observed, arena)
 if !ok { return {}, .Registry_Io_Failure }
 index, found := pc.resolve_target(facts, target.workflow_id, target.scope, target.origin_id, target.has_origin)
 if found != .None { return {}, found }
 return observed[index], .None
}

// Every mutation passes the rights, the target, the partition and the revision
// in this order before any write.
@(private)
admit :: proc(c: ^Catalog, operation: pc.Operation, target: Target, expected: Expectation, arena: mem.Allocator) -> (Observed, pc.Code) {
 if c == nil { return {}, .Workflow_Registry_Unavailable }
 if code := pc.rights_admit(rights(c.caller), operation); code != .None { return {}, code }
 item, code := find(c, target, arena)
 if code != .None { return {}, code }
 if refusal := pc.mutation_admit(item.facts); refusal != .None { return {}, refusal }
 live, ok := revision_of(item.facts.origin_id, item.sequence, arena)
 if !ok { return {}, .Registry_Io_Failure }
 return item, pc.check_revision(expected.revision, expected.has_revision, live)
}

list :: proc(c: ^Catalog, filter: pc.Filter, arena: mem.Allocator) -> ([]Entry, pc.Code) {
 observed, code := observe(c, arena)
 if code != .None { return nil, code }
 out := make([dynamic]Entry, arena)
 for item in observed {
  if !pc.filter_matches(filter, item.facts, arena) { continue }
  if _, ae := append(&out, Entry{facts = item.facts}); ae != nil { return nil, .Registry_Io_Failure }
 }
 return out[:], .None
}

detail :: proc(c: ^Catalog, target: Target, with_definition: bool, arena: mem.Allocator) -> (Entry, pc.Code) {
 item, code := find(c, target, arena)
 if code != .None { return {}, code }
 owner := c.project if item.facts.partition == .Project else c.user
 stored, err := catalog.registry_detail(owner, c.caller, item.facts.workflow_id, with_definition, arena)
 if err != .None { return {}, error_code(err) }
 item.facts.active = stored.head.active
 revision, ok := revision_of(item.facts.origin_id, stored.head.sequence, arena)
 if !ok { return {}, .Registry_Io_Failure }
 return Entry{facts = item.facts, revision = revision, definition = stored.bytes}, .None
}

@(private)
publish :: proc(c: ^Catalog, request: catalog.Registry_Request, arena: mem.Allocator) -> (i64, pc.Code) {
 sequence, outcome, err := catalog.registry_publish(c.user, c.caller, request, arena)
 if err != .None { return 0, error_code(err) }
 return sequence, outcome_code(outcome)
}

// The entry of a committed publication. A failure to describe it never turns
// the commit into a domain refusal.
@(private)
committed :: proc(c: ^Catalog, id: string, sequence: i64, active: bool, definition: []u8, arena: mem.Allocator) -> (Entry, pc.Code) {
 origin, ok := origin_of(c.user.root.authority, id, arena)
 if !ok { return {}, .Uncertain }
 revision, rok := revision_of(origin, sequence, arena)
 if !rok { return {}, .Uncertain }
 facts := pc.Facts{workflow_id = id, origin_id = origin, partition = .User, mutable = true, active = active}
 return Entry{facts = facts, revision = revision, definition = definition}, .None
}

// An overwrite is one update of the live head, so it keeps the activation state.
// A request that would also change that state is refused, because it would need
// a second transaction.
register :: proc(c: ^Catalog, id: string, definition: []u8, active, has_active, overwrite: bool, arena: mem.Allocator) -> (entry: Entry, overwritten: bool, code: pc.Code) {
 if c == nil { return {}, false, .Workflow_Registry_Unavailable }
 if refusal := pc.rights_admit(rights(c.caller), .Register); refusal != .None { return {}, false, refusal }
 item, found := find(c, {workflow_id = id, scope = .Auto}, arena)
 if found != .None && found != .Workflow_Not_Found { return {}, false, found }
 // A retired ID is refused by the publication itself.
 replace, refusal := pc.register_decide(item.facts, found == .None, false, overwrite)
 if refusal != .None { return {}, false, refusal }
 request := catalog.Registry_Request{operation = .Register, id = id, bytes = definition, active = !has_active || active}
 if replace {
  if has_active && active != item.facts.active { return {}, false, .Workflow_Registry_Unavailable }
  request.operation = .Update
  request.expected = {authority = c.user.root.authority, id = id, sequence = item.sequence}
  request.active = item.facts.active
 }
 sequence, published := publish(c, request, arena)
 if published != .None { return {}, false, published }
 entry, code = committed(c, id, sequence, request.active, definition, arena)
 return entry, replace, code
}

update :: proc(c: ^Catalog, target: Target, expected: Expectation, definition: []u8, arena: mem.Allocator) -> (Entry, pc.Code) {
 item, code := admit(c, .Update, target, expected, arena)
 if code != .None { return {}, code }
 id := item.facts.workflow_id
 request := catalog.Registry_Request{operation = .Update, id = id, bytes = definition, expected = {authority = c.user.root.authority, id = id, sequence = item.sequence}}
 sequence, published := publish(c, request, arena)
 if published != .None { return {}, published }
 return committed(c, id, sequence, item.facts.active, definition, arena)
}

remove :: proc(c: ^Catalog, target: Target, expected: Expectation, arena: mem.Allocator) -> pc.Code {
 item, code := admit(c, .Delete, target, expected, arena)
 if code != .None { return code }
 id := item.facts.workflow_id
 request := catalog.Registry_Request{operation = .Delete, id = id, expected = {authority = c.user.root.authority, id = id, sequence = item.sequence}}
 _, published := publish(c, request, arena)
 return published
}

set_active :: proc(c: ^Catalog, target: Target, expected: Expectation, desired, expected_active, has_expected_active: bool, arena: mem.Allocator) -> (Entry, pc.Code) {
 operation: pc.Operation = .Activate if desired else .Deactivate
 item, code := admit(c, operation, target, expected, arena)
 if code != .None { return {}, code }
 id := item.facts.workflow_id
 request := catalog.Activation_Request{
  id = id, active = desired,
  expected = {authority = c.user.root.authority, id = id, sequence = item.sequence}, has_expected = true,
  expected_active = expected_active, has_expected_active = has_expected_active,
 }
 result, err := catalog.set_activation(c.user, c.caller, request, arena)
 if err != .None { return {}, error_code(err) }
 return committed(c, id, result.key.sequence, result.active, nil, arena)
}

// DEACTIVATE of two through seven sources. retired receives the submitted
// sources in order after the commit.
consolidate :: proc(c: ^Catalog, limits: pc.Source_Limits, mode: pc.Retire_Mode, targets: []Target, replacement_id: string, definition: []u8, activate: bool, arena: mem.Allocator) -> (replacement: Entry, retired: []Entry, code: pc.Code) {
 if c == nil || c.user == nil { return {}, nil, .Workflow_Registry_Unavailable }
 if refusal := pc.rights_admit(rights(c.caller), .Consolidate, mode); refusal != .None { return {}, nil, refusal }
 if len(targets) > pc.SOURCES_CEILING { return {}, nil, .Invalid_Workflow }
 sources, se := make([]pc.Facts, len(targets), arena)
 requests, re := make([]catalog.Consolidate_Source, len(targets), arena)
 entries, ee := make([]Entry, len(targets), arena)
 if se != nil || re != nil || ee != nil { return {}, nil, .Registry_Io_Failure }
 for target, i in targets {
  item, found := find(c, target, arena)
  if found != .None { return {}, nil, found }
  id := item.facts.workflow_id
  sources[i] = item.facts
  requests[i] = {id = id, expected = {authority = c.user.root.authority, id = id, sequence = item.sequence}}
  next, _ := pc.retire(item.facts, mode)
  entries[i] = {facts = next}
 }
 observed, observe_code := observe(c, arena)
 if observe_code != .None { return {}, nil, observe_code }
 exists := false
 for item in observed { if item.facts.workflow_id == replacement_id { exists = true } }
 if refusal := pc.consolidate_admit(limits, rights(c.caller), mode, sources, replacement_id, exists); refusal != .None { return {}, nil, refusal }
 if mode == .Delete || len(targets) < catalog.CONSOLIDATE_MIN_SOURCES {
  sequence, refused := retire_together(c, mode, requests, replacement_id, definition, activate, arena)
  if refused != .None { return {}, nil, refused }
  replacement, code = committed(c, replacement_id, sequence, activate, definition, arena)
  return replacement, entries, code
 }

 key: catalog.Request_ID
 crypto.rand_bytes(key[:])
 receipt, err := catalog.consolidate(c.user, c.caller, key, {sources = requests, bytes = definition, activate = activate}, arena)
 if err != .None { return {}, nil, error_code(err) }
 defer catalog.release_receipt(&receipt)
 // The committed receipt names the replacement first. Read it back under the
 // name the admitted plan declared, not the one the caller expected.
 if len(receipt.items) == 0 { return {}, nil, .Uncertain }
 published_id, ce := strings.clone(receipt.items[0].key.id, arena)
 if ce != nil { return {}, nil, .Uncertain }
 stored, read_err := catalog.registry_detail(c.user, c.caller, published_id, false, arena)
 if read_err != .None { return {}, nil, .Uncertain }
 replacement, code = committed(c, stored.head.id, stored.head.sequence, stored.head.active, definition, arena)
 return replacement, entries, code
}
