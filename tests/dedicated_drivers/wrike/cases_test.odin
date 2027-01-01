#+test
#+build darwin
package dedicated_cases

import "core:testing"

@(test)
paired :: proc(t: ^testing.T) {
	testing.expect(t, exercise())
}
