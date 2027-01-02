package main

import sm "../../../odin/servicemanifest"

// Replay mutant selected at build time with -define:SERVICE_MUTANT=NAME. Empty is the
// production path. Each name corrupts exactly one input or one decision the runner hands
// to or takes from the production owner, and must diverge from the model at one step:
//   ignore_child_digest  the shared child bytes never reach the compiler
//   accept_alias         a colliding alias is renamed before compiling
//   drop_scope           the read scope is dropped from the grants in force
//   swap_output          input and output type IDs of external operations are swapped
//   promote_external     an external decision is reported as eligible
MUTANT :: #config(SERVICE_MUTANT, "")

MAX_EDITS :: 4
MAX_PULLS :: 2
MAX_SHARED :: 2
// Digits after the leading 's' keep every edit the same size as the original bytes.
CHILD_PREFIX :: 's'
CHILD_ZERO :: '0'
SHADOW_ALIAS :: "fetch-shadow"

// Row IDs by model row number. Row 0 is no row and selects nothing.
ROW_IDS := [ROW_COUNT + 1]string{"", "local/action/pull", "noko.document.convert", "noko.document.detect", "shared/action/fetch"}
// Alias spellings by model alias number.
ALIAS_NAMES := [4]string{"", "fetch", "detect", "tool"}

row_code :: proc(id: string) -> i64 {
	for known, code in ROW_IDS {
		if code != 0 && known == id {
			return i64(code)
		}
	}
	return 0
}

// The editable world. It is rebuilt into production inputs for every compile.
World :: struct {
	shared:  int, // copies of the shared child offered to the compiler, 1 once published
	pulls:   int, // local operations named pull, 1 once published
	aliases: [MAX_PULLS]i64,
	edits:   int,
}

// Compile the world through the production owner. Host pins are recomputed from the same
// material, as a host that follows its own edits would. Nothing is retained from the
// borrowed input arrays.
build_catalog :: proc(w: World) -> (sm.Catalog, sm.Error) {
	if w.pulls > MAX_PULLS || w.shared > MAX_SHARED {
		return {}, .Bad_Input
	}
	verbose := [1]sm.Arg_Spec{{name = "verbose", kind = .Flag, repeatable = true}}
	edges := [1]string{"shared"}
	shown_edits := w.edits
	if MUTANT == "ignore_child_digest" {
		shown_edits = 0
	}
	child_bytes := [2]u8{CHILD_PREFIX, u8(CHILD_ZERO + shown_edits)}

	fetch_in, fetch_out := "fin", "fout"
	pull_in, pull_out := "pin", "pout"
	if MUTANT == "swap_output" {
		fetch_in, fetch_out = fetch_out, fetch_in
		pull_in, pull_out = pull_out, pull_in
	}
	fetch_ops := [1]sm.External_Op{{kind = .Action, name = "fetch", input = fetch_in, output = fetch_out, scopes = {.Read}, args = verbose[:]}}
	pull_ops: [MAX_PULLS]sm.External_Op
	pull_aliases: [MAX_PULLS][1]string
	for i in 0 ..< w.pulls {
		code := w.aliases[i]
		alias := ALIAS_NAMES[code]
		if MUTANT == "accept_alias" && code == 1 {
			alias = SHADOW_ALIAS
		}
		pull_aliases[i][0] = alias
		pull_ops[i] = {
			kind   = .Action,
			name   = "pull",
			input  = pull_in,
			output = pull_out,
			scopes = {.Read},
			args   = verbose[:],
		}
		if code != 0 {
			pull_ops[i].aliases = pull_aliases[i][:]
		}
	}

	package_edges, local_edges: []string
	if w.shared > 0 {
		package_edges = edges[:]
		local_edges = edges[:]
	}
	local_content := "l"
	if w.pulls > 0 {
		local_content = "l+"
	}
	sources: [2 + MAX_SHARED]sm.Source
	count := 0
	sources[count] = {
		key      = "p",
		kind     = .Package,
		id       = "acme",
		version  = "1.0.0",
		content  = transmute([]byte)string("p"),
		children = package_edges,
	}
	count += 1
	sources[count] = {
		key      = "l",
		kind     = .Local,
		id       = "local",
		version  = "1.0.0",
		content  = transmute([]byte)local_content,
		children = local_edges,
		ops      = pull_ops[:w.pulls],
	}
	count += 1
	for _ in 0 ..< w.shared {
		sources[count] = {
			key     = "shared",
			kind    = .Package,
			id      = "shared",
			version = "2.0.0",
			content = child_bytes[:],
			ops     = fetch_ops[:],
		}
		count += 1
	}

	pins: [2]sm.Pin
	pin_count := 0
	digest, ok := sm.source_digest_of(sources[:count], "p")
	if !ok {
		return {}, .Bad_Input
	}
	pins[pin_count] = {key = "p", kind = .Package, id = "acme", version = "1.0.0", digest = digest}
	pin_count += 1
	if w.shared > 0 {
		digest, ok = sm.source_digest_of(sources[:count], "shared")
		if !ok {
			return {}, .Bad_Input
		}
		pins[pin_count] = {key = "shared", kind = .Package, id = "shared", version = "2.0.0", digest = digest}
		pin_count += 1
	}
	return sm.compile({platform = .Darwin, package_root = "p", local_root = "l", sources = sources[:count], pins = pins[:pin_count]})
}
