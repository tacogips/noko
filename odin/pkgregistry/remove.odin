// The pure decision of `registry remove`. The same rules are proved in
// proofs/Removal.lean and modeled in removal.qnt.
package pkgregistry

Removal :: enum u8 {
	Exhausted, // the retained rows could not be allocated
	Missing,
	Checked,
	Commit,
}

// A row is removed when it has the exact ID and, if a URL is given, that exact
// URL. Retained rows keep their order. Only Commit permits a write. `kept` is
// owned by the given allocator and is empty unless rows were matched.
plan_removal :: proc(rows: []Row, id, url: string, has_url, check: bool, allocator := context.allocator) -> (kept: []Row, outcome: Removal) {
	matched := 0
	for row in rows {
		if row.id == id && (!has_url || row.url == url) {matched += 1}
	}
	if matched == 0 {return nil, .Missing}
	retained, failed := make([]Row, len(rows) - matched, allocator)
	if failed != nil {return nil, .Exhausted}
	at := 0
	for row in rows {
		if row.id == id && (!has_url || row.url == url) {continue}
		retained[at] = row
		at += 1
	}
	return retained, .Checked if check else .Commit
}
