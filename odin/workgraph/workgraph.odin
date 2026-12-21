// Pure decisions of the loopback work list query. No OS, store, CLI, vendor or
// provider import. The host asks these questions and nothing else here.
package workgraph

// The one query root and the largest prefix of rows one response may carry.
ROOT_FIELD :: "workList"
ROW_LIMIT :: 6

// Whether the single read may start. Every condition must hold. The launch
// scope is valid, the principal is exactly the mount's, the operation is the
// query kind on the work root, the request was admitted, the transport borrow
// is live and no read was dispatched before.
grant :: proc "contextless" (scope_valid, identity, query_root, admitted, borrow: bool, dispatches: int) -> bool {
	return scope_valid && identity && query_root && admitted && borrow && dispatches == 0
}

// Admission of one operation: exact principal, query kind and root field.
admit :: proc "contextless" (identity, is_query, is_root: bool) -> bool {
	return identity && is_query && is_root
}

Prefix :: struct {
	shown:     int, // rows to return, at most ROW_LIMIT
	total:     int, // full row count including the anchor
	truncated: bool, // total exceeds ROW_LIMIT
}

// The first ROW_LIMIT rows of a list of total rows. A negative count is not a
// list and yields an empty, untruncated prefix.
prefix :: proc "contextless" (total: int) -> Prefix {
	if total < 0 {return {}}
	shown := total < ROW_LIMIT ? total : ROW_LIMIT
	return Prefix{shown = shown, total = total, truncated = total > ROW_LIMIT}
}
