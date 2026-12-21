package main

// External consumer of the public eventquery decisions. It imports the package
// as an outside caller would and checks the boundary vectors of the design.

import "core:fmt"
import "core:os"
import eventquery "../../../odin/eventquery"

failures := 0

expect :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.eprintfln("FAIL %s", what)
	}
}

main :: proc() {
	full := eventquery.Query_Ctx{true, true, true}
	for after in ([?]i64{0, 1, 5, 6, 4096}) {
		for limit in ([?]i64{1, 32, 64}) {
			expect(eventquery.admit(full, after, limit), "in-range bounds admitted")
		}
	}
	for pair in ([?][2]i64{{-1, 1}, {4097, 1}, {0, 0}, {0, 65}, {min(i64), 1}, {0, max(i64)}}) {
		expect(!eventquery.admit(full, pair[0], pair[1]), "out-of-range bounds denied")
	}
	expect(!eventquery.admit({false, true, true}, 0, 1), "foreign principal denied")
	expect(!eventquery.admit({true, false, true}, 0, 1), "mutation denied")
	expect(!eventquery.admit({true, true, false}, 0, 1), "other field denied")
	expect(eventquery.may_read(true, 0) && !eventquery.may_read(true, 1) && !eventquery.may_read(false, 0), "single read")
	expect(eventquery.may_publish(true, true, true, 1), "publish after confirmation")
	expect(!eventquery.may_publish(true, false, true, 1), "no publish unconfirmed")
	expect(!eventquery.may_publish(true, true, false, 1), "no publish unprojected")
	expect(!eventquery.may_publish(true, true, true, 2), "no publish after a second read")
	if failures != 0 { os.exit(1) }
	fmt.println("graphql-events consumer ok")
}
