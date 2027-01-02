#+build darwin
package runhost

// Confirmed reads of the typed hosts. Read only. Any doubt is false.

import re "../rerunevidence"
import tr "../typedrun"

// The identity record a saved run is bound to under the given workflow ID, with
// the record definition equal to the run's sealed definition.
identity_bound :: proc(root: string, id: u64, workflow_id: string, out: ^Identity_Record) -> bool {
	if !identity_read(root, id, out) { return false }
	if string(out[0:8]) != tr.MAGIC { return false }
	id_len := int(out[9 + tr.NAME_MAX])
	if id_len > tr.NAME_MAX || string(out[10 + tr.NAME_MAX:10 + tr.NAME_MAX + id_len]) != workflow_id { return false }
	receipt, reason := session_read(root, id)
	if reason != .None { return false }
	header, _, _, decoded := decode_binding(receipt.binding[:])
	definition := header.identity.definition
	if !decoded || string(definition[:]) != string(out[10 + 2 * tr.NAME_MAX:]) { return false }
	return identity_matches(root, id, out)
}

// The committed terminal cause name of a confirmed run, empty while pending.
terminal_cause :: proc(root: string, id: u64) -> (cause: string, ok: bool) {
	receipt, reason := session_read(root, id)
	if reason != .None { return "", false }
	return session_status(receipt).cause, true
}

// The verified recovery root of a run. A plain run is its own root. Every
// derived ancestor must read back through the confirmed lineage reader.
recovery_root :: proc(root: string, id: u64) -> (u64, bool) {
	p, err := new(Lineage_Projection)
	if err != nil { return 0, false }
	defer {
		p^ = {}
		free(p)
	}
	cur := id
	for _ in 0 ..= int(re.MAX_DEPTH) + 1 {
		receipt, reason := session_read(root, cur)
		if reason != .None { return 0, false }
		if !binding_is_derived(receipt.binding[:]) { return cur, true }
		if lineage_project(root, cur, p) != .None || p.l.parent == cur { return 0, false }
		cur = p.l.parent
	}
	return 0, false
}
