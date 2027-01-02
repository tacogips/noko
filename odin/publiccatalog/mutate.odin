package publiccatalog

import "core:strings"

Right :: enum u8 { Author, Delete, Activate, Deactivate, Consolidate }
Rights :: bit_set[Right; u8]

Operation :: enum u8 { Register, Update, Delete, Activate, Deactivate, Consolidate }
Retire_Mode :: enum u8 { Deactivate, Delete }

// The receipt layout holds positions 0 through 7, so one replacement and at most
// seven sources fit one consolidation.
SOURCES_CEILING :: 7

Source_Limits :: struct { min, max: int }
DEFAULT_SOURCE_LIMITS :: Source_Limits{2, SOURCES_CEILING}

// mode matters for Consolidate only.
required_rights :: proc(operation: Operation, mode: Retire_Mode) -> Rights {
 switch operation {
 case .Register, .Update: return {.Author}
 case .Delete: return {.Author, .Delete}
 case .Activate: return {.Activate}
 case .Deactivate: return {.Deactivate}
 case .Consolidate:
  if mode == .Delete { return {.Author, .Consolidate, .Delete} }
  return {.Author, .Consolidate}
 }
 return {.Author, .Delete, .Activate, .Deactivate, .Consolidate}
}

rights_admit :: proc(granted: Rights, operation: Operation, mode := Retire_Mode.Deactivate) -> Code {
 required := required_rights(operation, mode)
 return .None if required & granted == required else .Forbidden
}

// Only a mutable user workflow may ever change.
mutation_admit :: proc(entry: Facts) -> Code {
 if entry.partition != .User || entry.source_kind != .Workflow || entry.provenance != .Mutable || !entry.mutable {
  return .Immutable_Workflow
 }
 return .None
}

// An omitted expectation binds to the head the writer observes.
check_revision :: proc(supplied: string, has_supplied: bool, live: string) -> Code {
 if !has_supplied { return .None }
 if len(strings.trim_space(supplied)) == 0 { return .Invalid_Workflow }
 return .None if supplied == live else .Registry_Conflict
}

// A stale expected state conflicts even when the desired state already holds.
activation_decide :: proc(active, expected, has_expected, desired: bool) -> (write: bool, code: Code) {
 if has_expected && expected != active { return false, .Registry_Conflict }
 return active != desired, .None
}

// live is read only when exists. reserved marks an ID that has no live entry but
// that the store never hands out again.
register_decide :: proc(live: Facts, exists, reserved, overwrite: bool) -> (overwritten: bool, code: Code) {
 if !exists { return false, .Duplicate_Workflow if reserved else .None }
 if !overwrite { return false, .Duplicate_Workflow }
 if refusal := mutation_admit(live); refusal != .None { return false, refusal }
 return true, .None
}

source_limits_valid :: proc(limits: Source_Limits) -> bool {
 return 1 <= limits.min && limits.min <= limits.max && limits.max <= SOURCES_CEILING
}

// sources are the live entries the submitted targets resolved to, in submitted
// order. Any refusal means that no source and no replacement changes.
consolidate_admit :: proc(limits: Source_Limits, granted: Rights, mode: Retire_Mode, sources: []Facts, replacement_id: string, replacement_exists: bool) -> Code {
 if refusal := rights_admit(granted, .Consolidate, mode); refusal != .None { return refusal }
 if !source_limits_valid(limits) { return .Workflow_Registry_Unavailable }
 if len(sources) < limits.min || len(sources) > limits.max { return .Invalid_Workflow }
 for source, i in sources {
  if refusal := mutation_admit(source); refusal != .None { return refusal }
  if source.workflow_id == replacement_id { return .Invalid_Workflow }
  for previous in sources[:i] {
   if previous.workflow_id == source.workflow_id { return .Invalid_Workflow }
  }
 }
 return .Duplicate_Workflow if replacement_exists else .None
}

// The state of one source after its committed retirement.
retire :: proc(source: Facts, mode: Retire_Mode) -> (next: Facts, removed: bool) {
 next = source
 next.active = false
 return next, mode == .Delete
}
