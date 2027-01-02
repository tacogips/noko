#+build darwin
package webcli

import "core:sys/posix"
import lw "../localweb"
import "../webhost"

@(private = "file")
ACCOUNT_HELP :: `Usage: noko serve --account-console --port PORT --auth-root ROOT --auth-origin http://localhost:PORT

Serve public health and the numeric loopback document. Account and data routes are disabled.
ROOT must be an existing absolute private directory separate from HOME/.noko.
PORT must be canonical decimal in 1..65535, excluding 80.
`

@(private)
Account_Options :: struct {
	root, origin, raw_port: string,
	port: u16,
}

// The three strings borrow the original arguments for the synchronous serve call.
@(private)
parse_account :: proc(tail: []string) -> (Account_Options, lw.Account_Result) {
	if len(tail) == 1 && (tail[0] == "--help" || tail[0] == "-h") {return {}, .help}
	if len(tail) != 6 {return {}, .exit_2}
	options: Account_Options
	for i := 0; i < len(tail); i += 2 {
		value := tail[i + 1]
		if len(value) == 0 || value[0] == '-' {return {}, .exit_2}
		field: ^string
		switch tail[i] {
		case "--port": field = &options.raw_port
		case "--auth-root": field = &options.root
		case "--auth-origin": field = &options.origin
		case: return {}, .exit_2
		}
		if field^ != "" {return {}, .exit_2}
		field^ = value
	}
	guard := lw.account_init()
	if lw.account_parse(&guard, .candidate, options.raw_port, options.origin) != .parsed {
		return {}, .exit_2
	}
	options.port = guard.port
	return options, .parsed
}

@(private)
account_main :: proc(tail: []string) -> int {
	options, result := parse_account(tail)
	if result == .help {
		if !write_all(1, ACCOUNT_HELP) {return report("writing the result failed", 1)}
		return 0
	}
	if result != .parsed {return report("invalid account console options", 2)}
	if !quota_environment_clear() {return report("account console excludes environment resource grants", 2)}
	home := string(posix.getenv("HOME"))
	if len(home) == 0 || home[0] != '/' {return report("HOME must be an absolute directory", 1)}
	return serve_exit(webhost.serve(home, "default", options.port, announce, account = webhost.Account_Mount{
		enabled = true,
		root = options.root,
		origin = options.origin,
		raw_port = options.raw_port,
		document = browser_document(),
	}))
}
