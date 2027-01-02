package main

import "core:slice"
import fp "../../flowplan"
import registry "../../connectors/registry"
import flowrun "../../flowrun"
import guides "../../guides"
import operator "../../operator"

@(private)
connector_social_route :: proc(id: string) -> (^registry.Family, Connector_CLI_Family, bool) {
	if connector_cli_invalid {return nil, {}, false}
	for route in connector_cli_families[:connector_cli_count] {
		if route.id != id {continue}
		family, registered := registry.find(id)
		if !registered || family.social == nil {return nil, {}, false}
		return family, route, true
	}
	return nil, {}, false
}

@(private)
connector_social_unavailable :: proc() -> int {
	return service_error("noko: native connector registration unavailable\n", 1)
}

@(private)
connector_social_usage :: proc() -> int {
	return service_error("noko: use FAMILY --help --operations or FAMILY OP --help --operation\n", 2)
}

@(private)
connector_social_run :: proc(args: []string) -> int {
	// The early help route normally catches this, including malformed help.
	if code, handled := connector_social_help(args); handled {return code}
	if len(args) < 2 {return connector_social_usage()}
	family, route, found := connector_social_route(args[0])
	if !found {return connector_social_unavailable()}
	if family.id == "x" && len(args) == 2 && (args[1] == "help" || args[1] == "--version" || args[1] == "-V") {
		if args[1] == "help" {return connector_social_guide("x")}
		return connector_social_invoke(route, args)
	}
	for operation in family.operations {
		if args[1] != operation.id {continue}
		// X uses the shared saved preview grammar. The other families keep
		// their own preview options and select the same checked catalog step.
		if family.id == "x" {
			flowrun.native_ignore_sigpipe()
			if code, claimed := social_workflow_preview(args[1:], fp.Native_Op.X); claimed {return code}
		}
		return connector_social_invoke(route, args)
	}
	for command in family.social.commands {
		if registry.social_words_match(args[1:], command.words) {
			return connector_social_invoke(route, args)
		}
	}
	return service_error("noko: unknown or unsupported connector operation\n", 2)
}

@(private)
connector_social_invoke :: proc(route: Connector_CLI_Family, args: []string) -> int {
	flowrun.native_ignore_sigpipe()
	if code, handled := route.run(args); handled {return code}
	return service_error("noko: connector command refused\n", 2)
}

@(private)
connector_social_guide :: proc(id: string, skill := false) -> int {
	if _, _, found := connector_social_route(id); !found {return connector_social_unavailable()}
	storage: [guides.RENDER_CAP]u8
	text, rendered := guides.render_social(registry.social_family(id), storage[:], skill)
	if !rendered {return service_error("noko: connector guide does not fit\n", 1)}
	flowrun.native_ignore_sigpipe()
	return help_write(text)
}

@(private)
connector_social_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 {return 0, false}
	tail := args[1:]
	x_help_word := args[0] == "x" && tail[len(tail)-1] == "help"
	if !x_help_word && !slice.contains(tail, "--help") && !slice.contains(tail, "-h") {return 0, false}
	if len(tail) == 1 {return connector_social_guide(args[0]), true}
	list := len(tail) == 2 && tail[0] == "--help" && tail[1] == "--operations"
	single := (len(tail) == 3 && tail[1] == "--help" && tail[2] == "--operation") ||
	          (len(tail) == 2 && (tail[1] == "--help" || tail[1] == "-h" || x_help_word))
	if args[0] == "meta-marketing" {
		if code, handled := metamarketing_alias_help(tail); handled {return code, true}
	}
	if !list && !single &&
	   (slice.contains(tail, "--operations") || slice.contains(tail, "--operation")) {
		return connector_social_usage(), true
	}
	family, route, found := connector_social_route(args[0])
	if !found {return connector_social_unavailable(), true}
	if list {return connector_social_blocks(family.social.operations), true}
	if single {
		for row, i in family.social.operations {
			if row.name == tail[0] {return connector_social_blocks(family.social.operations[i:i+1]), true}
		}
		if len(tail) == 3 {return service_error("noko: unknown connector operation\n", 2), true}
	}
	if args[0] == "x" && len(tail) == 3 && (tail[2] == "--help" || tail[2] == "-h" || x_help_word) &&
	   (tail[0] == "stream" && (tail[1] == "sample" || tail[1] == "filtered") ||
	    tail[0] == "graphql" && tail[1] == "query" ||
	    tail[0] == "auth" && (tail[1] == "login" || tail[1] == "status" || tail[1] == "refresh" || tail[1] == "logout")) {
		return route.help(args)
	}
	// Delegate only an exact local selector followed by help, with no operands.
	// No help request reaches run, including a malformed help tail.
	if tail[len(tail)-1] == "--help" || tail[len(tail)-1] == "-h" || x_help_word {
		for command in family.social.commands {
			if command.operation == "" && len(command.words) == len(tail)-1 &&
			   registry.social_words_match(tail, command.words) {
				if code, handled := route.help(args); handled {return code, true}
				break
			}
		}
	}
	return connector_social_usage(), true
}

@(private)
connector_social_blocks :: proc(operations: []registry.Social_Operation) -> int {
	// Validate every block before publishing the first. Reuse a single bounded
	// buffer regardless of family size. Output failures stop immediately.
	storage: [registry.SOCIAL_HELP_BLOCK_CAP]u8
	for row in operations {
		if _, fits := operator.render_social_operation(row, storage[:]); !fits {
			return service_error("noko: connector operation help does not fit\n", 1)
		}
	}
	flowrun.native_ignore_sigpipe()
	for row in operations {
		block, fits := operator.render_social_operation(row, storage[:])
		if !fits {return 1}
		if code := help_write(string(block)); code != 0 {return code}
	}
	return 0
}
