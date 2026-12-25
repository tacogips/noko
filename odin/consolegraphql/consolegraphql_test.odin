#+test
package consolegraphql

import "core:testing"
import gql "../../vendor/odin-graphql/graphql"

// The public mount serves version one, so its shape is the historical one.
@(test)
version_one_keeps_the_historical_shape :: proc(t: ^testing.T) {
	s: Schema
	schema_init(&s, .V1, nil)
	testing.expect_value(t, s.queries[0].name, "consoleInstances")
	testing.expect_value(t, s.queries[1].name, "consoleInstance")
	testing.expect_value(t, s.queries[2].name, "opsOverview")
	testing.expect_value(t, len(s.queries[0].args), 0)
	testing.expect_value(t, len(s.types[2].fields), 16)
	testing.expect_value(t, len(s.types[3].fields), 3)

	request, decoded := decode(.V1, INSTANCES_FIELD, gql.v_obj(nil))
	testing.expect(t, decoded)
	items := []Instance_View{{definition = {id = "alpha", workflow_id = "report"}, observed = {status = "stopped"}}}
	value, projected := project(.V1, request, {profile = "default", revision = 2, items = items}, context.temp_allocator)
	if !testing.expect(t, projected) { return }
	testing.expect_value(t, len(value.fields), 3)
	rows, found := gql.value_get(value, "items")
	if !testing.expect(t, found && len(rows.items) == 1) { return }
	testing.expect_value(t, len(rows.items[0].fields), 16)
	_, scoped := gql.value_get(rows.items[0], "scope")
	testing.expect(t, !scoped)
	env, _ := gql.value_get(rows.items[0], "environmentVariables")
	testing.expect_value(t, len(env.items), 0)
}
