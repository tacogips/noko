#+build darwin
package runhost

import rs "../runstate"
import st "../runstore"

@(private)
events_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	acc := (^Page_Acc)(ctx)
	if acc != nil {acc_observe(acc, revision, record)}
}

// Read one bounded page of the confirmed committed journal. The caller lends
// root for this call and owns the returned value. Any error returns a zero page.
session_events :: proc(root: string, id, after, limit: u64) -> (page: Event_Page, reason: st.Reason) {
	if !events_args_ok(id, after, limit) {return {}, .Invalid}
	acc: Page_Acc
	acc_init(&acc, after, limit)
	receipt, r := session_read_observed(root, id, events_observe, &acc)
	if r != .None {return {}, r}
	return acc_finish(&acc, id, receipt.revision, true)
}
