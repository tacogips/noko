package catalog

// The pure publication rule behind the public workflow registry mutations
// (docs/migration/noko-graphql-catalog-roots.md). proofs/RegistryRoots.lean
// proves it and registry_roots.qnt walks it. No IO and no allocation.

Registry_Operation :: enum u8 { Register, Update, Delete }

Registry_Outcome :: enum u8 { Publish, Forbidden, Invalid, Full, Duplicate, Missing, Reserved, Conflict, Pinned }

// Facts of one request. live_principal is the authenticated host principal and
// expected is the client fence. A register has no fence.
Registry_Facts :: struct {
 operation: Registry_Operation,
 live_principal, author, delete: bool,
 input_valid, capacity: bool,
 exists: bool,
 head: Head,
 expected: Snapshot,
 ordinal: i64,
 exclusive_fence: bool,
}

// next is meaningful only for Publish. Every other outcome means zero writes.
Registry_Decision :: struct { outcome: Registry_Outcome, next: Head }

registry_intent :: proc(operation: Registry_Operation) -> Intent {
 switch operation {
 case .Register: return .Import
 case .Update: return .Update
 case .Delete: return .Delete
 }
 return .Consolidate
}

registry_decide :: proc(facts: Registry_Facts) -> Registry_Decision {
 if !facts.live_principal || !facts.author { return {outcome = .Forbidden} }
 if facts.operation == .Delete && !facts.delete { return {outcome = .Forbidden} }
 if !facts.input_valid { return {outcome = .Invalid} }
 if !facts.capacity { return {outcome = .Full} }
 transition := decide(facts.head, registry_intent(facts.operation), facts.expected, {exists = facts.exists, ordinal = facts.ordinal, exclusive_fence = facts.exclusive_fence, target_content_exists = true})
 switch transition.error {
 case .None: return {.Publish, transition.next}
 case .Reserved: return {outcome = .Duplicate if facts.operation == .Register else .Reserved}
 case .Missing: return {outcome = .Missing}
 case .Conflict: return {outcome = .Conflict}
 case .Pinned: return {outcome = .Pinned}
 case .Full: return {outcome = .Full}
 case .Invalid_Target: return {outcome = .Invalid}
 }
 return {outcome = .Invalid}
}
