#+test
#+build darwin
package main

import "core:testing"

@(test)
media_native_port_owns_observation_run_and_renewal :: proc(t: ^testing.T) {
	cli := media_native_cli()
	adapter := media_cli_adapter(&cli)
	testing.expect(t, cli.tools.native_observe != nil && cli.tools.run != nil && adapter.renew != nil)
}
