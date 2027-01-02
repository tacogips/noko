// Decode Quint ITF into explicit input and observation types. Expectations
// never supply operation inputs or contribute to the production state.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import c "../../../odin/connectors/webcollect"
import adapter "../transition"

Big :: struct {
	decimal: string `json:"#bigint"`,
}
Ledger :: struct {
	ticket, page, target, attempt, result, credit: Big,
}
Snapshot :: struct {
	phase, revision, pages, target, charged, decoded, sends, dispatched: Big,
	order, depths, items: []Big,
	ledger: []Ledger,
	open: bool,
}
Input :: struct {
	op: string,
	ticket, shape: Big,
}
Row :: struct {
	input: Input,
	cur, prev: Snapshot,
	decision: string,
}
Trace :: struct {
	states: []Row,
}

number :: proc(v: Big) -> int {
	n, ok := strconv.parse_int(v.decimal, 10)
	if !ok {os.exit(2)}
	return n
}

compare :: proc(actual: ^adapter.Runner, expected: ^Snapshot) -> string {
	s := &actual.value
	if int(s.phase) != number(expected.phase) + 1 {return "phase"}
	if int(s.revision) != number(expected.revision) {return "revision"}
	if int(s.pages) != number(expected.pages) {return "pages"}
	if int(s.target) != number(expected.target) {return "target"}
	if int(s.charged) != number(expected.charged) {return "charged"}
	if int(s.decoded) != number(expected.decoded) {return "decoded"}
	if int(actual.sent) != number(expected.sends) {return "send count"}
	if int(actual.high) != number(expected.dispatched) {return "dispatch high water"}
	if actual.open != expected.open {return "open"}
	if int(s.scheduled) != len(expected.order) || len(expected.order) != len(expected.depths) {return "queue length"}
	if int(s.count) != len(expected.items) {return "item count"}
	if int(s.requests) != len(expected.ledger) {return "ledger length"}
	for key, i in s.page_keys[:s.scheduled] {
		id := number(expected.order[i])
		if id < 0 || id > 3 || c.url_text(&s.page_keys[i].url) != adapter.page_name(id) ||
		   int(key.depth) != number(expected.depths[i]) {return "page key or depth"}
	}
	for id, i in expected.items {
		n := number(id)
		if n < 1 || n > 3 || c.url_text(&s.items[i]) != adapter.item_name(n) {return "ordered item"}
	}
	for e, i in s.ledger[:s.requests] {
		want := expected.ledger[i]
		if int(e.ticket) != number(want.ticket) || int(e.page) != number(want.page) ||
		   int(e.target) != number(want.target) || int(e.attempt) != number(want.attempt) ||
		   int(e.result) != number(want.result) || int(e.credit) != number(want.credit) {return "ledger entry"}
	}
	return ""
}

main :: proc() {
	if len(os.args) < 2 {os.exit(2)}
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {os.exit(2)}
		trace: Trace
		if json.unmarshal(data, &trace) != nil || len(trace.states) < 2 || trace.states[0].input.op != "init" {os.exit(2)}
		r: adapter.Runner
		for &row, i in trace.states {
			if i > 0 {
				if diff := compare(&r, &row.prev); diff != "" {
					fmt.eprintfln("%s step %d %s: prior %s", path, i, row.input.op, diff)
					os.exit(1)
				}
			}
			decision := adapter.apply(&r, row.input.op, number(row.input.ticket), number(row.input.shape))
			if decision == .Invalid {os.exit(2)}
			if fmt.tprintf("%v", decision) != row.decision {
				fmt.eprintfln("%s step %d %s: decision got %v want %s", path, i, row.input.op, decision, row.decision)
				os.exit(1)
			}
			if diff := compare(&r, &row.cur); diff != "" {
				fmt.eprintfln("%s step %d %s: %s", path, i, row.input.op, diff)
				os.exit(1)
			}
		}
		fmt.printfln("replayed %d steps %s", len(trace.states)-1, path)
	}
}
