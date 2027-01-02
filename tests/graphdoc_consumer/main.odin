package main

// An external consumer of odin/graphdoc. It imports only public packages.
//
//   consumer file FILE DOCUMENT NAME VARIABLES
//   consumer runtime SESSION ROOT DOCUMENT NAME VARIABLES
//   consumer sdl file|runtime
//
// An empty NAME or VARIABLES is absent. Output and exit status follow
// `noko graphql`: the envelope or SDL plus one LF. Every response is executed
// with a tracking allocator, so a leak or a second owner fails the run.

import "core:mem"
import "core:os"
import "core:strconv"
import graphdoc "../../odin/graphdoc"
import graphdoc_local "../../odin/graphdoc/local"
import gql "../../vendor/odin-graphql/graphql"

die :: proc(text: string, code: int) -> ! {
	os.write_string(os.stderr, text)
	os.write_string(os.stderr, "\n")
	os.exit(code)
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	allocator := mem.tracking_allocator(&track)
	args := os.args[1:]
	code := 0
	if len(args) == 2 && args[0] == "sdl" && (args[1] == "file" || args[1] == "runtime") {
		profile := graphdoc.Profile.File
		if args[1] == "runtime" { profile = .Runtime }
		text, err := graphdoc.profile_sdl(profile, allocator)
		if err != .None { die("local failure", 1) }
		os.write_string(os.stdout, text)
		os.write_string(os.stdout, "\n")
		graphdoc.destroy_sdl(&text, allocator)
	} else {
		target: graphdoc.Target
		rest: []string
		if len(args) == 5 && args[0] == "file" {
			target = graphdoc.File_Target{path = args[1]}
			rest = args[2:]
		} else if len(args) == 6 && args[0] == "runtime" {
			id, ok := strconv.parse_u64_of_base(args[1], 10)
			if !ok { die("usage", 2) }
			target = graphdoc_local.runtime_target(args[2], id)
			rest = args[3:]
		} else {
			die("usage", 2)
		}
		request := graphdoc.Request{document = rest[0], variables = rest[2]}
		if len(rest[1]) != 0 { request.operation_name = rest[1] }
		response, err := graphdoc.execute_graphql_document(target, request, allocator)
		if err != .None { die("local failure", 1) }
		os.write(os.stdout, response.body)
		os.write_string(os.stdout, "\n")
		code = 0 if response.outcome == .Data else 1
		gql.destroy_response(&response, allocator)
	}
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 { die("ownership failure", 3) }
	os.exit(code)
}
