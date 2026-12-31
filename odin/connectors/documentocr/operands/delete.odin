package documentocr_operands

import "core:mem"
import "core:slice"
import "../spec"

// The selector is an exact, canonically ordered set of document IDs and
// revision IDs. Filters and alternate revision selectors are refused.
delete_body :: proc(input: string, ceiling: u64, a: mem.Allocator) -> (out: string, count: int, ok: bool) {
	root := parse(input, a) or_return
	if root.kind != .Array || len(root.items) == 0 ||
	   len(root.items) > spec.MAX_DELETE || u64(len(root.items)) > ceiling {return "", 0, false}
	ids: [spec.MAX_DELETE]string
	// The document id, not the serialized revision field, orders the set.
	Target :: struct {id, encoded: string}
	bodies: [spec.MAX_DELETE]Target
	for row, i in root.items {
		if !only(row, {"unmanagedDocId", "gcsManagedDocId", "revisionRef"}) || len(row.keys) != 2 {return "", 0, false}
		revision := member(row, "revisionRef") or_return
		if !only(revision, {"revisionId"}) {return "", 0, false}
		rev := text(revision, "revisionId") or_return
		if !spec.segment(rev) {return "", 0, false}
		if unmanaged, exists := member(row, "unmanagedDocId"); exists {
			if !only(unmanaged, {"docId"}) {return "", 0, false}
			ids[i] = text(unmanaged, "docId") or_return
			if !spec.segment(ids[i]) {return "", 0, false}
		} else {
			managed := member(row, "gcsManagedDocId") or_return
			if !only(managed, {"cwDocId"}) {return "", 0, false}
			ids[i] = text(managed, "cwDocId") or_return
			if !spec.segment(ids[i]) {return "", 0, false}
			// Require the dataset-local managed ID alone. A caller-provided
			// foreign Storage URI is never admitted as a deletion target.
		}
		if slice.contains(ids[:i], ids[i]) {return "", 0, false}
		b := open(spec.MAX_JSON, a)
		emit(&b, row, a)
		bodies[i].id = ids[i]
		bodies[i].encoded = value(&b) or_return
	}
	slice.sort_by(bodies[:len(root.items)], proc(i, j: Target) -> bool {return i.id < j.id})
	b := open(spec.MAX_JSON, a)
	write(&b, "{\"datasetDocuments\":{\"individualDocumentIds\":{\"documentIds\":[")
	for entry, i in bodies[:len(root.items)] {
		if i != 0 {write(&b, ",")}
		write(&b, entry.encoded)
	}
	write(&b, "]}}}")
	encoded := value(&b) or_return
	return encoded, len(root.items), true
}
