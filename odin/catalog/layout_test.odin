#+test
package catalog

import "core:testing"

// The exhaustive table matches the theorems of proofs/Lifecycle.lean.
@(test)
layout_rule_keeps_every_supported_store_supported :: proc(t: ^testing.T) {
 supported := 0
 for bits in 0..<8 {
  have := Extensions{marker = bits & 1 != 0, facts = bits & 2 != 0, definitions = bits & 4 != 0}
  if !supported_extensions(have) { continue }
  supported += 1
  for write in Write_Kind {
   next := extend_layout(have, write)
   testing.expect(t, supported_extensions(next))
   testing.expect(t, (!have.marker || next.marker) && (!have.facts || next.facts) && (!have.definitions || next.definitions))
   testing.expect(t, extend_layout(next, write) == next)
   switch write {
   case .Ordinary: testing.expect(t, next == have)
   case .Toggle: testing.expect(t, next.marker)
   case .Consolidation: testing.expect(t, next.facts)
   case .Edit: testing.expect(t, next.definitions)
   }
  }
 }
 testing.expect_value(t, supported, 5)
 testing.expect(t, extend_layout({}, .Toggle) == Extensions{marker = true})
 testing.expect(t, extend_layout({}, .Consolidation) == Extensions{facts = true})
 testing.expect(t, extend_layout({}, .Edit) == Extensions{definitions = true})
 testing.expect(t, extend_layout({facts = true}, .Toggle) == JOINT_EXTENSIONS)
}
