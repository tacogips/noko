package flowapi

// Argv routing for `noko workflow serve` (design.md "Host boundary"). Pure: no
// file, stream, environment or process effect. The tail is the borrowed argv
// after `workflow serve`. No credential, listener option, URL or second input
// is accepted on the command line.

import fg "../flowgraph"

Route :: enum u8 {
	Usage,
	Help,
	Serve,
	Serve_Once,
}

HELP_TEXT :: `usage: noko workflow serve [--once] FILE
Serve a read-only GraphQL view of one local workflow file on 127.0.0.1.
FILE is one explicit local JSON path, read once. The server never runs the
workflow: it reports static topology (metadata, nodes, steps, dependencies,
diagnostics) as counts and zero-based indices, with bounded pagination.
stdin must carry the per-run secret from the launcher: exactly 64 lowercase
hex characters and one LF, then EOF. Requests send it as
"Authorization: Bearer <secret>". The secret is never taken from argv or the
environment. On success stdout receives one line, http://127.0.0.1:PORT/graphql
(POST, application/json). Each connection serves one request. The server
handles at most 64 requests, or one with --once, and stops after 60 seconds.
`

USAGE_LINE :: "noko: workflow serve: usage\n"

// Match the borrowed tail literally.
route :: proc(tail: []string) -> (r: Route, path: string) {
	switch len(tail) {
	case 1:
		if tail[0] == "--help" { return .Help, "" }
		if path_ok(tail[0]) { return .Serve, tail[0] }
	case 2:
		if tail[0] == "--once" && path_ok(tail[1]) { return .Serve_Once, tail[1] }
	}
	return .Usage, ""
}

@(private)
path_ok :: proc "contextless" (p: string) -> bool {
	return fg.valid_path_arg(p) && len(p) <= fg.MAX_PATH_BYTES
}
