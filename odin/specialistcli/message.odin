package specialistcli

// The one place where a message of a transport reaches a workflow. See
// docs/migration/noko-matrix.md.

import "core:strings"

MESSAGE_PLACEHOLDER :: "{{message}}"

@(private = "file")
CANONICAL_PLACEHOLDER :: `"` + MESSAGE_PLACEHOLDER + `"`

// Replaces the text of each literal node that is exactly the placeholder, and
// writes the canonical workflow with those texts to out. source is a workflow
// that already compiled. The message is data: it cannot add nodes or keys.
// filled is false when no node asks for it. Scratch memory is temporary. For
// a source that compiled only a lack of memory makes ok false, and out then
// holds a partial text that must not be used.
fill_message :: proc(source, message: string, out: ^strings.Builder) -> (filled: bool, ok: bool) {
	buffer := strings.builder_make(context.temp_allocator)
	canonical(source, &buffer) or_return
	document := strings.to_string(buffer)
	written := 0
	nodes, has_nodes := json_member(document, "nodes")
	if has_nodes {
		items := json_elements(nodes) or_return
		for item in items {
			kind, has_kind := json_member(item, "kind")
			value, has_value := json_member(item, "text")
			if !has_kind || !has_value {continue}
			// Canonical strings have one spelling, so the slices are compared
			// as they are. Nothing is decoded that could fail and be skipped.
			if kind != `"literal"` || value != CANONICAL_PLACEHOLDER {continue}
			// value is a slice of document.
			at := int(uintptr(raw_data(value)) - uintptr(raw_data(document)))
			put_string(out, document[written:at]) or_return
			put_quoted(out, message) or_return
			written = at + len(value)
			filled = true
		}
	}
	put_string(out, document[written:]) or_return
	return filled, true
}
