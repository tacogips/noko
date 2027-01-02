package operator

Query_Help :: enum u8 {
	Pass,
	Listing,
	Leaf,
	Serve,
	Usage,
}

// The service host selects this supplement before its generic help shortcut.
QUOTA_SERVE_HELP :: `Usage: noko serve --profile SERVICE --profile-dir ROOT --graphql-quota-fd N --port 0

Serve the subscriptionUsage query on authenticated loopback POST /graphql.
SERVICE is the explicit web partition. ROOT is the absolute private profile
catalog. The query's profile is an explicitly delegated quota subject.
--graphql-quota-fd N (3..2147483647) consumes a matching inherited private
pipe grant for SERVICE at startup. A web bearer alone grants no quota read.
This mode excludes public GraphQL, writer, store, editor, auth-root, console,
catalog and other resource grants, including grant settings in the environment.
`

@(private = "file")
option_named :: proc "contextless" (arg, name: string) -> bool {
	if arg == name {return true}
	return len(arg) > len(name) && arg[len(name)] == '=' && arg[:len(name)] == name
}

@(private = "file")
supplement_help :: proc "contextless" (tail: []string, marker: string, mode: Query_Help) -> Query_Help {
	// Existing named subcommands own their tails.
	if len(tail) == 0 || len(tail[0]) == 0 || tail[0][0] != '-' {
		return .Pass
	}
	if len(tail) == 2 && tail[0] == "--help" && tail[1] == marker {
		return mode
	}
	for arg in tail {
		if option_named(arg, marker) {return .Usage}
	}
	return .Pass
}

// tail follows ai. Call after guide dispatch and before generic AI help.
// Pass leaves the leaf execution parser or the existing AI dispatch in charge.
ai_query_help :: proc "contextless" (tail: []string) -> Query_Help {
	if len(tail) != 0 && tail[0] == "subscription-usage" {
		leaf := tail[1:]
		if len(leaf) == 1 && (leaf[0] == "--help" || leaf[0] == "-h") {
			return .Leaf
		}
		for arg in leaf {
			if option_named(arg, "--help") || option_named(arg, "-h") {return .Usage}
		}
		return .Pass
	}
	return supplement_help(tail, "--queries", .Listing)
}

// tail follows serve. Call before any legacy help, option or environment lookup.
serve_query_help :: proc "contextless" (tail: []string) -> Query_Help {
	return supplement_help(tail, "--quota", .Serve)
}
