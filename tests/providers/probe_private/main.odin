// Every name below is private. This package must not compile.
package main

import pv "../../../odin/providers"
import ps "../../../odin/providers/store"

main :: proc() {
	_ = pv.drop_observation
	_ = pv.reports_match
	_ = ps.write_snapshot
	_ = ps.read_snapshot
	_ = ps.db_open
	_ = ps.sqlite3_open_v2
}
