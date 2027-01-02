package catalog

// The pure storage upgrade rule. odin/catalog/proofs/Lifecycle.lean proves the
// same comparisons and lifecycle.qnt walks them.

Extensions :: struct { marker, facts, definitions: bool }

// The kind of an effective write. Previews, refusals, replays and no-ops are
// not writes.
Write_Kind :: enum { Ordinary, Toggle, Consolidation, Edit }

JOINT_EXTENSIONS :: Extensions{marker = true, facts = true, definitions = true}

supported_extensions :: proc(have: Extensions) -> bool {
 if have.facts { return have.marker == have.definitions }
 return !(have.marker && have.definitions)
}

// A store keeps its single extension until a write needs a second one.
extend_layout :: proc(have: Extensions, write: Write_Kind) -> Extensions {
 switch write {
 case .Ordinary:
 case .Toggle:
  if have.marker { return have }
  if have.facts || have.definitions { return JOINT_EXTENSIONS }
  return {marker = true}
 case .Consolidation:
  if have.facts { return have }
  if have.marker || have.definitions { return JOINT_EXTENSIONS }
  return {facts = true}
 case .Edit:
  if have.definitions { return have }
  if have.marker || have.facts { return JOINT_EXTENSIONS }
  return {definitions = true}
 }
 return have
}

// The meta version of a supported set of extensions.
extension_version :: proc(have: Extensions) -> i64 {
 if !have.facts { return 1 }
 return 3 if have.marker else 2
}
