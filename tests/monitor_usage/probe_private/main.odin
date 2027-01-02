// Negative probe. This program must not compile.
package main

import rh "../../../odin/runhost"

main :: proc() {
	_ = rh.mon_usage_pair
	_ = rh.mon_usage_capture
	_ = rh.progress_publish_pair
	_ = rh.Monitor_Claim
}
