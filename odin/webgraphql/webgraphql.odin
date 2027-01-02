// Package webgraphql holds the wire shapes shared by the local GraphQL mount
// and its probe: the one launch query and the strict reading of its answer.
// Pure and borrowing only. See docs/migration/noko-graphql-host-and-probe.md.
package webgraphql

import "core:strconv"
import "core:unicode/utf8"
import ins "../instances"

PROBE_ROOT :: "webProbe"
PORT_FIELD :: "port"
STORE_FIELD :: "instanceStore"
INSTANCES_FIELD :: "instances"
IDENTITY_FIELD :: "identity"
REVISION_FIELD :: "revision"

// The body every probe sends.
PROBE_REQUEST :: `{"query":"{ ` + PROBE_ROOT + ` { ` + PORT_FIELD + ` ` + STORE_FIELD + ` ` + INSTANCES_FIELD + ` { ` + IDENTITY_FIELD + ` ` + REVISION_FIELD + ` } } }"}`

// The sample holds at most this many instances.
SAMPLE_LIMIT :: 1

@(private)
ENVELOPE_OPEN :: `{"data":{"` + PROBE_ROOT + `":{"` + PORT_FIELD + `":`
@(private)
STORE_MEMBER :: `,"` + STORE_FIELD + `":`
@(private)
INSTANCES_MEMBER :: `,"` + INSTANCES_FIELD + `":`
@(private)
ITEM_OPEN :: `[{"` + IDENTITY_FIELD + `":"`
@(private)
REVISION_MEMBER :: `","` + REVISION_FIELD + `":"`
@(private)
ITEM_CLOSE :: `"}]`
@(private)
ENVELOPE_CLOSE :: `}}}`

@(private)
take :: proc(rest: ^string, literal: string) -> bool {
	if len(rest^) < len(literal) || rest^[:len(literal)] != literal {return false}
	rest^ = rest^[len(literal):]
	return true
}

// The text before the next quote. The quote stays.
@(private)
quoted :: proc(rest: ^string) -> string {
	end := 0
	for end < len(rest^) && rest^[end] != '"' {end += 1}
	text := rest^[:end]
	rest^ = rest^[end:]
	return text
}

// Exactly the data envelope this launch's engine emits for PROBE_REQUEST. The
// grammar is fixed in order and spacing, so duplicate members, errors, extra
// data and another endpoint's reply all fail.
probe_valid :: proc(body: string, port: u16) -> bool {
	if !utf8.valid_string(body) {return false}
	rest := body
	if !take(&rest, ENVELOPE_OPEN) {return false}
	digits: [5]u8
	if !take(&rest, strconv.write_uint(digits[:], u64(port), 10)) {return false}
	if !take(&rest, STORE_MEMBER) {return false}
	granted := take(&rest, "true")
	if !granted && !take(&rest, "false") {return false}
	if !take(&rest, INSTANCES_MEMBER) {return false}
	switch {
	case !granted:
		if !take(&rest, "null") {return false}
	case take(&rest, "[]"):
	case:
		if !take(&rest, ITEM_OPEN) || !ins.public_id(quoted(&rest)) || !take(&rest, REVISION_MEMBER) {return false}
		revision, canonical := ins.parse_revision(quoted(&rest))
		if !canonical || revision == 0 || !take(&rest, ITEM_CLOSE) {return false}
	}
	return rest == ENVELOPE_CLOSE
}
