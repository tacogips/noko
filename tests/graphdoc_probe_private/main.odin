package main

// Negative import probe. This program must not compile: every name below is
// internal to its package. The gate checks one refusal per name.

import flowapi "../../odin/flowapi"
import graphdoc "../../odin/graphdoc"

main :: proc() {
	_ = graphdoc.encode_envelope
	_ = graphdoc.request_check
	_ = graphdoc.schema_sdl
	_ = flowapi.create_service
	_ = flowapi.read_bounded
	_ = flowapi.authorize_root
}
