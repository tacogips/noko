#+build darwin
package runhost

import rs "../runstate"
import st "../runstore"

// Only default-size boundaries are offered by Operations. Each offset came
// from a record observed in the confirmed walk. The last entry (the head)
// addresses the empty page, including when the last payload page is short.
Instance_Page_Index :: struct {
	count: int,
	after: [rs.MAX_REVISION / SESSION_EVENTS_DEFAULT_LIMIT + 2]u64,
}

@(private)
Instance_Events_Acc :: struct {
	page: Page_Acc,
	index: Instance_Page_Index,
	in_page: int,
}

@(private)
instance_event_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	acc := (^Instance_Events_Acc)(ctx)
	events_observe(&acc.page, revision, digest, record)
	if acc.page.failed || record == nil {return}
	acc.in_page += 1
	if acc.in_page == SESSION_EVENTS_DEFAULT_LIMIT {
		if acc.index.count >= len(acc.index.after) {
			acc.page.failed = true
			return
		}
		acc.index.after[acc.index.count] = revision
		acc.index.count += 1
		acc.in_page = 0
	}
}

// One validated walk yields the redacted page, terminal stamp and bounded
// seek index. No record body or borrowed data escapes.
pinned_events :: proc(
	root: string, id: u64, pin: Plan_Pin, after, limit: u64, index: ^Instance_Page_Index = nil,
) -> (Event_Page, Pinned_Terminal, st.Reason) {
	if index != nil {index^ = {}}
	if !events_args_ok(id, after, limit) {return {}, {}, .Invalid}
	acc: Instance_Events_Acc
	acc_init(&acc.page, after, limit)
	acc.index.count = 1
	why: st.Reason
	terminal := pinned_confirm(root, id, pin, instance_event_observe, &acc, &why)
	if why != .None {return {}, {}, why}
	page, finish := acc_finish(&acc.page, id, terminal.revision, terminal.revision != 0)
	if finish != .None {return {}, {}, finish}
	if index != nil {
		if acc.index.after[acc.index.count - 1] != terminal.revision {
			if acc.index.count >= len(acc.index.after) {return {}, {}, .Bad_Result}
			acc.index.after[acc.index.count] = terminal.revision
			acc.index.count += 1
		}
		index^ = acc.index
	}
	return page, terminal, .None
}
