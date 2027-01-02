#+test
package cataloggraphql

import "core:testing"
import gql "../../vendor/odin-graphql/graphql"
import pc "../publiccatalog"

@(test)
public_retained_text_round_trips_only_in_its_own_context :: proc(t: ^testing.T) {
 arena := context.temp_allocator
 defer free_all(context.temp_allocator)
 key := [4]u8{1, 2, 3, 4}
 ctx := pc.Retain_Context{secret = key[:], principal = "local", origin_id = "aa/demo"}
 source := `{"id":"demo","nodes":[{"id":"n","text":"private"}]}`
 stored, decoded := decode_definition(transmute([]u8)source, arena)
 testing.expect(t, decoded)
 shown, ok := protect_definition(transmute([]u8)source, ctx, arena)
 testing.expect(t, ok)
 hidden, encoded := encode_definition(shown, arena)
 testing.expect(t, encoded)
 testing.expect(t, string(hidden) != source)

 expanded, code := expand_definition(shown, stored, ctx, "", arena)
 testing.expect_value(t, code, Code.None)
 bytes, _ := encode_definition(expanded, arena)
 testing.expect_value(t, string(bytes), source)

 // Another workflow, another principal and no stored document all refuse.
 elsewhere := ctx
 elsewhere.origin_id = "aa/other"
 _, code = expand_definition(shown, stored, elsewhere, "", arena)
 testing.expect_value(t, code, Code.Invalid_Workflow)
 other := ctx
 other.principal = "remote"
 _, code = expand_definition(shown, stored, other, "", arena)
 testing.expect_value(t, code, Code.Invalid_Workflow)
 _, code = expand_definition(shown, gql.v_null(), ctx, "", arena)
 testing.expect_value(t, code, Code.Invalid_Workflow)
}
