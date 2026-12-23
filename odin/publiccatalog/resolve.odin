package publiccatalog

import "core:mem"
import "core:strings"

// Absent members place no restriction. All present predicates must hold.
Filter :: struct {
 query, description: string,
 has_query, has_description: bool,
 active, has_active: bool,
 scope: Scope,
 source_kind: Source_Kind,
 has_source_kind: bool,
 provenance: Provenance,
 has_provenance: bool,
 mutable, has_mutable: bool,
}

scope_admits :: proc(scope: Scope, partition: Partition) -> bool {
 switch scope {
 case .Auto: return true
 case .Project: return partition == .Project
 case .User: return partition == .User
 }
 return false
}

// Text comparison ignores case. Temporary lower case copies use the arena.
filter_matches :: proc(filter: Filter, entry: Facts, arena: mem.Allocator) -> bool {
 if !scope_admits(filter.scope, entry.partition) { return false }
 if filter.has_source_kind && entry.source_kind != filter.source_kind { return false }
 if filter.has_provenance && entry.provenance != filter.provenance { return false }
 if filter.has_mutable && entry.mutable != filter.mutable { return false }
 if filter.has_active && entry.active != filter.active { return false }
 if filter.has_description && (!entry.has_description || !contains_fold(entry.description, filter.description, arena)) { return false }
 if !filter.has_query { return true }
 if contains_fold(entry.workflow_id, filter.query, arena) { return true }
 return entry.has_description && contains_fold(entry.description, filter.query, arena)
}

@(private)
contains_fold :: proc(text, part: string, arena: mem.Allocator) -> bool {
 return strings.contains(strings.to_lower(text, arena), strings.to_lower(part, arena))
}

// AUTO prefers the project partition. A supplied origin pins one exact entry and
// never falls back to another one. index is -1 unless code is None.
resolve_target :: proc(entries: []Facts, workflow_id: string, scope: Scope, origin_id: string, has_origin: bool) -> (index: int, code: Code) {
 if has_origin && len(strings.trim_space(origin_id)) == 0 { return -1, .Invalid_Origin }
 index = -1
 seen := false
 for entry, i in entries {
  if entry.workflow_id != workflow_id || !scope_admits(scope, entry.partition) { continue }
  seen = true
  if has_origin && entry.origin_id != origin_id { continue }
  if index < 0 || (entry.partition == .Project && entries[index].partition == .User) { index = i }
 }
 if index >= 0 { return index, .None }
 return -1, .Invalid_Origin if seen else .Workflow_Not_Found
}
