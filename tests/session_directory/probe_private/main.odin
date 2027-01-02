#+build darwin
package main

// Every name here is internal. The build must refuse each one with a not
// exported diagnostic.

import runhost "../../../odin/runhost"
import "../../../odin/sessiondirectory"

main :: proc() {
	_ = runhost.session_directory_observed
	_ = runhost.directory_confirm
	_ = runhost.directory_scan
	_ = runhost.directory_parse
	_ = runhost.directory_final_check
	_ = sessiondirectory.row_before
	_ = sessiondirectory.row_matches
}
