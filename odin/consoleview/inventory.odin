package consoleview

// Pure decisions of the durable inventory console
// (docs/migration/noko-graphql-console-inventory.md). Callers pass keys that
// are already validated. No IO happens here.

// The most instance keys one grant, publication or page may carry. It must equal
// the page bound of the instance owner, which the host asserts at compile time.
MAX_KEYS :: 32
MAX_RUNS :: MAX_KEYS

// Every entry is a canonical identifier and no entry repeats.
allow_valid :: proc "contextless" (allow: []string) -> bool {
	if len(allow) > MAX_KEYS { return false }
	for id, i in allow {
		if !id_ok(id) { return false }
		for other in allow[:i] {
			if other == id { return false }
		}
	}
	return true
}

contains :: proc "contextless" (set: []string, id: string) -> bool {
	for item in set {
		if item == id { return true }
	}
	return false
}

// Indices of the stored keys that the grant allows. Stored keys must rise
// strictly in byte order, so a repeated or reordered key refuses the whole list,
// even when it is hidden.
select_visible :: proc "contextless" (stored, allow: []string, out: []int) -> (n: int, ok: bool) {
	for key, i in stored {
		if i > 0 && !(stored[i - 1] < key) { return 0, false }
		if !contains(allow, key) { continue }
		if n == len(out) { return 0, false }
		out[n] = i
		n += 1
	}
	return n, true
}

page_limit_ok :: proc "contextless" (limit: i64) -> bool {
	return limit >= 1 && limit <= MAX_KEYS
}

// The half open range of one page over strictly rising keys. The cursor is
// exclusive and need not exist.
page_bounds :: proc "contextless" (keys: []string, after: string, has_after: bool, limit: int) -> (from, to: int, more: bool) {
	if has_after {
		for from < len(keys) && keys[from] <= after { from += 1 }
	}
	to = min(len(keys), from + max(limit, 0))
	return from, to, to < len(keys)
}

// Order by decreasing session. A repeated session refuses the whole set, also
// beyond the returned prefix.
order_sessions :: proc "contextless" (sessions: []u64, order: []int) -> bool {
	if len(order) != len(sessions) { return false }
	for i in 0 ..< len(sessions) {
		j := i
		for j > 0 && sessions[order[j - 1]] <= sessions[i] {
			if sessions[order[j - 1]] == sessions[i] { return false }
			order[j] = order[j - 1]
			j -= 1
		}
		order[j] = i
	}
	return true
}

// The identity of one workflow across instances.
Workflow_Key :: struct {
	scope, source_id, workflow_id: string,
}

workflow_key :: proc "contextless" (w: Workflow) -> Workflow_Key {
	return {w.scope, w.source_id, w.workflow_id}
}

workflow_key_less :: proc "contextless" (a, b: Workflow_Key) -> bool {
	if a.scope != b.scope { return a.scope < b.scope }
	if a.source_id != b.source_id { return a.source_id < b.source_id }
	return a.workflow_id < b.workflow_id
}

// Two records of one key must describe one identical graph.
workflow_equal :: proc(a, b: Workflow) -> bool {
	if workflow_key(a) != workflow_key(b) || a.name != b.name || a.source_kind != b.source_kind { return false }
	if a.entry != b.entry || a.manager != b.manager || a.steps_truncated != b.steps_truncated { return false }
	if len(a.steps) != len(b.steps) || len(a.nodes) != len(b.nodes) || len(a.transitions) != len(b.transitions) { return false }
	for s, i in a.steps {
		if s != b.steps[i] { return false }
	}
	for n, i in a.nodes {
		if n != b.nodes[i] { return false }
	}
	for t, i in a.transitions {
		if t != b.transitions[i] { return false }
	}
	return true
}

// Two edges with one descriptor are a duplicate.
transitions_unique :: proc "contextless" (w: Workflow) -> bool {
	for t, i in w.transitions {
		for other in w.transitions[:i] {
			if other == t { return false }
		}
	}
	return true
}
