#+test
package flowapi

import "core:testing"

@(test)
catalog_capacity_boundary_test :: proc(t: ^testing.T) {
 bounds := Catalog_Projection_Bounds{known = true, id = 128, snapshot = 181, bytes = 100, request = 32}
 for action in ([]Catalog_Action{.Import, .Update, .Restore, .Delete}) {
  size, ok := catalog_mutation_capacity(action, bounds, 8*1024*1024)
  testing.expect(t, ok)
  _, exact := catalog_mutation_capacity(action, bounds, size)
  _, short := catalog_mutation_capacity(action, bounds, size-1)
  testing.expect(t, exact && !short)
 }
 _, unknown := catalog_mutation_capacity(.Import, {}, 1024)
 _, query := catalog_mutation_capacity(.List, bounds, 1024)
 bounds.id = max(int)
 _, overflow := catalog_mutation_capacity(.Import, bounds, 1024)
 testing.expect(t, !unknown && !query && !overflow)
}
