// Independent consumer of the public doctorstorage surface.
package main

import ds "../../../odin/doctorstorage"
import dsl "../../../odin/doctorstorage/local"
import "core:fmt"
import "core:os"

main :: proc() {
	report, refusal := dsl.observe(dsl.Request{home = "relative", working_dir = "/", cwd = "/"}, context.allocator)
	defer dsl.report_destroy(&report, context.allocator)
	rows := [2]ds.Row{{"/s/b", 1, 0}, {"/s/a", 1, 1}}
	total, ok := ds.rank(rows[:])
	if refusal != .Base_Path || !ok || total != 2 || rows[0].path != "/s/a" {
		os.exit(1)
	}
	fmt.println("doctorstorage consumer ok")
}
