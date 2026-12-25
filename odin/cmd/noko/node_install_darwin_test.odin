#+test
#+build darwin
package main

import "core:testing"

@(test)
node_install_usage_exits_two :: proc(t: ^testing.T) {
	testing.expect_value(t, node_install_main({"--refresh"}), 2)
}
