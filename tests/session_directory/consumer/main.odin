package main

// External consumer of the public session directory decisions.

import "core:fmt"
import "core:os"
import sd "../../../odin/sessiondirectory"

failures := 0

expect :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.eprintfln("FAIL %s", what)
	}
}

main :: proc() {
	rows: [2]sd.Row
	for &row, i in rows {
		row.run_id = u64(10 - 8 * i)
		row.start_ms = 5
		expect(sd.row_set_workflow(&row, "flow"), "workflow id accepted")
	}
	page, reason := sd.select(rows[:], {op = .List, limit = sd.DEFAULT_LIMIT})
	expect(reason == .None && page.count == 2 && page.items[0].run_id == 2 && page.items[1].run_id == 10, "tie order")
	next, why := sd.select(rows[:], {op = .List, limit = 1, after = 2})
	expect(why == .None && next.count == 1 && next.items[0].run_id == 10, "exclusive cursor")
	_, invalid := sd.select(rows[:], {op = .Latest, limit = 1})
	expect(invalid == .Invalid, "latest takes no limit")
	if failures != 0 { os.exit(1) }
	fmt.println("session-directory consumer ok")
}
