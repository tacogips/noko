package main

// An independent consumer of the public surface of odin/pdfinspect. It
// imports the package from outside and may use only exported names.

import "core:fmt"
import "core:os"
import pdfinspect "../.."

main :: proc() {
	if !pdfinspect.admit(0, 5, 5) || pdfinspect.admit(1, 5, 5) || !pdfinspect.admit(max(u64), 0, max(u64)) {
		fmt.eprintln("admit boundary")
		os.exit(1)
	}
	b: pdfinspect.Budget
	ins, f := pdfinspect.inspect(nil, &b, context.allocator)
	if f.status != .Damaged || f.finding != .Header || ins.attachments != nil {
		fmt.eprintln("empty input must be refused")
		os.exit(1)
	}
	s := pdfinspect.pub_step(pdfinspect.pub_init(), {op = .Admit, files = 1, bytes = 1})
	if s.phase != .Admitted || s.remaining != pdfinspect.MAX_PUBLISHED - 1 || s.committed {
		fmt.eprintln("publication decision")
		os.exit(1)
	}
	if pdfinspect.finding_code(.Page_Cycle) != "page-cycle" || pdfinspect.limit_code(.Charge) != "charge" {
		fmt.eprintln("codes")
		os.exit(1)
	}
	fmt.println("pdfinspect consumer ok")
}
