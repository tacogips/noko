// Pure grant, confirmation and publication decisions of the loopback session
// comparison query. Scalar inputs only. No OS, store, transport, vendor or
// provider import. The command asks these questions and nothing else here.
package diffgraph

// The one query root.
ROOT_FIELD :: "sessionDiff"

// Two disjoint sets of 256 rows. This is also the container entry limit.
MAX_ENTRIES :: 512

// Nodes of the fixed selection. One root object, two side objects with four
// scalars each, five flags, four counts and the entries list make 21 nodes.
// Every entry is one object and 14 scalars.
ROOT_NODES :: 21
ENTRY_NODES :: 15

// Caps for result and projected nodes and for the response.
NODE_CAP :: 16384
RESPONSE_CAP :: 512 * 1024

// Upper bounds of the serialized text. The head covers the envelope, the
// fixed labels and both sides. An entry covers its labels and widest values.
HEAD_BYTES :: 1024
ENTRY_BYTES :: 400

// The largest value of a GraphQL Int.
INT_MAX :: 2147483647

// A deliberately private name. tests/diffgraph_consumer/private_probe must fail
// to compile when it reaches for it, which shows the package boundary holds.
@(private)
private_probe :: proc "contextless" () -> bool {
	return true
}

// Admission of one operation: exact principal, query kind and root field.
admit :: proc "contextless" (identity, is_query, is_root: bool) -> bool {
	return identity && is_query && is_root
}

// Whether the single read may start. Every condition must hold. The launch
// scope is valid, the principal is exactly the mount's, the operation is the
// query kind on the root, the request was admitted, the transport borrow is
// live and no read was dispatched before.
grant :: proc "contextless" (scope_valid, identity, query_root, admitted, borrow: bool, dispatches: int) -> bool {
	return scope_valid && identity && query_root && admitted && borrow && dispatches == 0
}

// The launch pair is valid when both IDs are nonzero. Self comparison is valid.
scope_valid :: proc "contextless" (left, right: u64, root_present: bool) -> bool {
	return root_present && left != 0 && right != 0
}

// The ordered IDs a read returned equal the ordered pair bound at launch.
// A reversed pair of unequal IDs does not match.
ids_match :: proc "contextless" (bound_left, bound_right, got_left, got_right: u64) -> bool {
	return bound_left != 0 && bound_right != 0 && bound_left == got_left && bound_right == got_right
}

// A read is confirmed when the owner was returned successfully, the ordered IDs
// match the bound pair and both revisions are nonzero.
confirmed :: proc "contextless" (owner_ok: bool, bound_left, bound_right, got_left, got_right, revision_left, revision_right: u64) -> bool {
	return owner_ok && ids_match(bound_left, bound_right, got_left, got_right) && revision_left != 0 && revision_right != 0
}

// The granted read settles as a success only for a confirmed read whose
// projection is complete.
settles :: proc "contextless" (is_confirmed, complete: bool) -> bool {
	return is_confirmed && complete
}

// A value may be published only after a successful settlement of exactly one
// granted read that was confirmed and completely projected, and only once.
publish :: proc "contextless" (settled, is_confirmed, complete: bool, reads: int, published: bool) -> bool {
	return settled && is_confirmed && complete && reads == 1 && !published
}

// A u32 field is representable as a GraphQL Int.
int_ok :: proc "contextless" (v: u64) -> bool {
	return v <= INT_MAX
}

// Result and projected nodes of a response with the given entry count. The
// arithmetic is checked, so an overflow or a negative count is refused.
nodes_for :: proc "contextless" (entries: int) -> (nodes: int, ok: bool) {
	if entries < 0 || entries > MAX_ENTRIES { return 0, false }
	if entries > (max(int) - ROOT_NODES) / ENTRY_NODES { return 0, false }
	return ROOT_NODES + entries * ENTRY_NODES, true
}

// Upper bound of the serialized response for a count, with checked arithmetic.
response_bound :: proc "contextless" (entries: int) -> (bytes: int, ok: bool) {
	if entries < 0 || entries > MAX_ENTRIES { return 0, false }
	if entries > (max(int) - HEAD_BYTES) / ENTRY_BYTES { return 0, false }
	return HEAD_BYTES + entries * ENTRY_BYTES, true
}

// The whole response fits every budget at this entry count.
budget_ok :: proc "contextless" (entries: int) -> bool {
	nodes, nodes_ok := nodes_for(entries)
	bytes, bytes_ok := response_bound(entries)
	return nodes_ok && bytes_ok && nodes <= NODE_CAP && bytes <= RESPONSE_CAP
}
