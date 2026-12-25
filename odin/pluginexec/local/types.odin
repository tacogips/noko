// Native adapter of the legacy plugin commands. Decisions live in pluginexec.
// Contract: docs/migration/noko-legacy-plugin-exec-acquire.md
package pluginexec_local

import "base:runtime"
import transport "../../connectors/transport"

EXIT_OK :: 0
EXIT_FAILURE :: 1
EXIT_USAGE :: 2

// Caller selected roots. All strings are borrowed for one call.
Env :: struct {
	home:            string,
	xdg_config_home: string,
	cwd:             string,
	executable:      string, // path of the running noko binary
	transport:       ^transport.Test_Setup, // Test only. No command fills it; the gate checks this.
}

// out and diagnostic are owned. Release with destroy_result.
Result :: struct {
	code:       int,
	out:        string,
	diagnostic: string, // zero or more complete lines
	allocator:  runtime.Allocator,
}

destroy_result :: proc(r: ^Result) {
	delete(r.out, r.allocator)
	delete(r.diagnostic, r.allocator)
	r^ = {}
}
