package main

// External consumer of the public modelquery decisions. It imports the package
// as an outside caller would and checks the boundary vectors of the design.

import "core:fmt"
import "core:os"
import modelquery "../../../odin/modelquery"

failures := 0

expect :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.eprintfln("FAIL %s", what)
	}
}

main :: proc() {
	full := modelquery.Query_Ctx{true, true, true, true}
	expect(modelquery.admit(full), "the one root is admitted")
	expect(!modelquery.admit({false, true, true, true}), "foreign principal denied")
	expect(!modelquery.admit({true, false, true, true}), "mutation denied")
	expect(!modelquery.admit({true, true, false, true}), "other field denied")
	expect(!modelquery.admit({true, true, true, false}), "arguments denied")
	expect(modelquery.may_read(true, 0) && !modelquery.may_read(true, 1) && !modelquery.may_read(false, 0), "single read")
	expect(modelquery.may_publish(true, true, true, 1), "publish after a successful projected read")
	expect(!modelquery.may_publish(true, false, true, 1), "no publish after a failed read")
	expect(!modelquery.may_publish(true, true, false, 1), "no publish unprojected")
	expect(!modelquery.may_publish(false, true, true, 1), "no publish without a grant")
	expect(!modelquery.may_publish(true, true, true, 2), "no publish after a second read")
	expect(!modelquery.has_last(0) && modelquery.has_last(1), "last choice appears exactly after a dispatch")
	expect(modelquery.member_ok(1, 2) && !modelquery.member_ok(2, 2), "choice membership")
	if failures != 0 { os.exit(1) }
	fmt.println("graphql-models consumer ok")
}
