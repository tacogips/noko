package x

import "core:sys/posix"
import "core:time"
import sa "../socialauth"
import soc "../soceffects"
import "spec"

// Supplied, exact invocation coordinates. These carry no lease and do not
// authorize an operation until the corresponding owner verifies each binding.
Related_Right :: struct {
	right: spec.Right,
	account: string,
}

File_Root :: struct {
	path: string,
	root: posix.FD,
}

File_Rights :: struct {
	read, create: []string,
	roots: []File_Root,
}

KV_State :: struct {
	root, store, scope, key: string,
}

State_File :: struct {path: string}
State_Target :: union {State_File, KV_State}
Local_Capability :: struct {
	right: spec.Right,
	account, root: string,
	target: State_Target,
	limits: sa.Limits,
	max_files: u8,
	generation: soc.Digest,
}

Invocation_Sink :: struct {
	user: rawptr,
	emit: Stream_Sink,
}

Plan_Inputs :: struct {
	previous: soc.Intent_ID,
	prior_state: soc.Digest,
	files: []soc.File_Ref,
}

MAX_RELATED_RIGHTS :: spec.MAX_RELATED_RIGHTS
MAX_FILE_RIGHTS :: 16

// Borrowed for a single foreground call. Host-owned roots and callbacks
// remain live through return. Call sites using the original v1 shape leave
// this absent. Lane owners add checked bindings, snapshots and plan recipes
// to Operation under their own lifetime rules.
Invocation :: struct {
	related: []Related_Right,
	files: File_Rights,
	local: []Local_Capability,
	sink: Invocation_Sink,
	deadline: time.Tick,
	plan: Plan_Inputs,
}
