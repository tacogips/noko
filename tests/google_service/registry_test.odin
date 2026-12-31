package google_service_consumer

import "core:testing"
import registry "../../odin/connectors/registry"

@(test)
registered_service_metadata :: proc(t: ^testing.T) {
	family, ok := registry.find("google-service")
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, family.credential_header, "Authorization")
	testing.expect_value(t, family.credential_prefix, "Bearer ")
	testing.expect_value(t, len(family.hosts), 4)
	testing.expect_value(t, len(family.operations), 22)
	for op in family.operations {
		testing.expect_value(t, op.scope, op.id)
	}
}
