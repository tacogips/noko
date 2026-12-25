#+test
package flowapi

import "core:testing"

@(private="file")
activate :: `{"query":"mutation { activateWorkflow(input: {target: {workflowId: \"a\", scope: USER, originId: \"o\"}, expectedDefinitionRevision: \"r\", expectedActivationState: DEACTIVATED}) { accepted } }"}`

@(test)
catalog_activation_admission_test :: proc(t: ^testing.T) {
 principal := 1
 limits := service_limits()
 bounds := Catalog_Projection_Bounds{known = true}
 action, ok := catalog_admit(&principal, {.Activate}, transmute([]byte)string(activate), bounds, limits)
 testing.expect(t, ok)
 testing.expect_value(t, action, Catalog_Action.Activate)
 // No other grant exposes the mutation.
 others := [?]Catalog_Grants{{}, {.Deactivate}, {.Read, .Source, .Author, .Delete}}
 for grants in others {
  _, admitted := catalog_admit(&principal, grants, transmute([]byte)string(activate), bounds, limits)
  testing.expect(t, !admitted)
 }
 refused := [?]string{
  `{"query":"mutation { x: activateWorkflow(input: {target: {workflowId: \"a\", scope: USER, originId: \"o\"}, expectedDefinitionRevision: \"r\", expectedActivationState: DEACTIVATED}) { accepted } }"}`,
  `{"query":"mutation { activateWorkflow(input: {target: {workflowId: \"a\", scope: USER, originId: \"o\"}, expectedDefinitionRevision: \"r\", expectedActivationState: DEACTIVATED}) { accepted } unknown }"}`,
  `{"query":"mutation { activateWorkflow(input: {target: {workflowId: \"a\", scope: OTHER, originId: \"o\"}, expectedDefinitionRevision: \"r\", expectedActivationState: DEACTIVATED}) { accepted } }"}`,
  `{"query":"mutation { activateWorkflow(input: {target: {workflowId: \"a\", scope: USER, originId: \"o\"}, expectedDefinitionRevision: \"r\"}) { accepted } }"}`,
  `{"query":"{ workflowActivationOnly }"}`,
 }
 for request in refused {
  _, admitted := catalog_admit(&principal, {.Activate}, transmute([]byte)request, bounds, limits)
  testing.expect(t, !admitted)
 }
 // The fixed payload bound is reserved before any effect.
 small := limits
 small.response_bytes = CATALOG_ACTIVATION_RESPONSE_BYTES - 1
 _, ok = catalog_admit(&principal, {.Activate}, transmute([]byte)string(activate), bounds, small)
 testing.expect(t, !ok)
}
