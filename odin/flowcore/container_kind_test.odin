#+test
package flowcore

import "core:testing"

@(test)
container_row_is_a_declared_repeat :: proc(t: ^testing.T) {
	testing.expect_value(t, u8(Node_Kind.Container), u8(9))
	testing.expect_value(t, kind_traits(.Container),
		Kind_Traits{input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = 4096})
	testing.expect_value(t, result_limit(.Container, 0), 4096)
	testing.expect_value(t, result_limit(.Container, 1), 4096)
}
