#+build darwin
package meshcli

// `noko mesh serve` with an agent. The host comes from the caller, so this
// package stays free of the adapter.

import approot "../approot"
import serve "../meshserve"
import "core:sys/posix"

// The same root and environment rules as process_main and run_default.
process_agent_serve :: proc(host: serve.Agent_Host, token: string) -> int {
	root := posix.getenv(ROOT_ENV)
	options: serve.Options
	if bind := posix.getenv(serve.LOCAL_BIND_ENV); bind != nil {
		options.has_local_bind, options.local_bind = true, string(bind)
	}
	if bound := posix.getenv(serve.MAX_REQUESTS_ENV); bound != nil {
		options.has_max_requests, options.max_requests = true, string(bound)
	}
	options.agent = host
	options.token = token
	home := posix.getenv("HOME")
	home_text := home == nil ? "" : string(home)
	s := Streams{out_fd = 1, err_fd = 2}
	switch approot.choose(root != nil, home_text) {
	case .Explicit:
		return run({"serve"}, s, string(root), options)
	case .Default, .No_Home:
	}
	return run_default({"serve"}, s, home_text, options)
}
