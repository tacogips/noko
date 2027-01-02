package main

// Independent consumer of the public odin/eventvalidation decisions only.

import "core:fmt"
import "core:os"
import ev "../../odin/eventvalidation"

expect :: proc(ok: bool, why: string) {
	if !ok {
		fmt.eprintln("event validation consumer:", why)
		os.exit(1)
	}
}

main :: proc() {
	m: ev.Machine
	ev.parse(&m, true)
	ev.load(&m, .Clean, 2)
	expect(ev.authorize(&m, ev.scope_admitted(.User, false, true)), "admitted scope refused")
	ev.open(&m, true)
	expect(ev.resolve(&m, 0, .Live) == .None, "live was a miss")
	expect(ev.resolve(&m, 1, .Absent) == .Unknown_Workflow, "absent was not named")
	ev.close(&m, true)
	expect(ev.publishable(m), "report not publishable")
	expect(ev.publish(&m, true) == 1, "a miss did not exit 1")
	ev.reset(&m)
	ev.parse(&m, true)
	ev.load(&m, .Clean, 0)
	expect(ev.publish(&m, true) == 0, "restored clean run failed")
	fmt.println("event validation consumer ok")
}
