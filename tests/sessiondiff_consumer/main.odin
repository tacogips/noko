package main

// An independent consumer of the public odin/sessiondiff API. It imports only
// that package and uses exported names by value. It exits 0 and prints one line
// on success. Any failure prints the reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import sd "../../odin/sessiondiff"

fail :: proc(why: string) {
	fmt.eprintln("sessiondiff consumer:", why)
	os.exit(1)
}

main :: proc() {
	// Two empty projections are compatible and equal.
	l, r: sd.Projection
	rep, ok := sd.compare(&l, &r, context.allocator)
	if !ok {fail("compare of empty projections failed")}
	if !rep.compatible || !rep.equal {fail("empty projections are not equal")}
	if len(rep.entries) != 0 || rep.added != 0 || rep.removed != 0 || rep.changed != 0 {fail("empty report has entries")}
	sd.report_release(&rep, context.allocator)

	// Missing operands are invalid, never equal and never different.
	if sd.classify(nil, &r, context.allocator) != .Invalid {fail("nil left is not invalid")}
	if sd.classify(&l, nil, context.allocator) != .Invalid {fail("nil right is not invalid")}
	if sd.classify(&l, &r, context.allocator) != .Equal {fail("empty pair is not equal")}

	// The publication decision confirms only when every item holds.
	all := sd.Confirmation{true, true, true, true, true, true}
	if sd.confirm(all) != .Confirm {fail("full confirmation was rejected")}
	for i in 0 ..< 6 {
		c := all
		switch i {
		case 0: c.lock_held = false
		case 1: c.left_valid = false
		case 2: c.right_valid = false
		case 3: c.left_stable = false
		case 4: c.right_stable = false
		case 5: c.pins_ok = false
		}
		if sd.confirm(c) != .Reject {fail("a missing item was confirmed")}
	}
	fmt.println("sessiondiff consumer ok")
}
