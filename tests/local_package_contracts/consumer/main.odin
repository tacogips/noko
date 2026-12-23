// Independent user of the public boundary only.
package main

import "core:os"
import cli "../../../odin/pkgcli"
import view "../../../odin/pkgview"

main :: proc() {
	if !cli.claims("status") || !cli.claims("install") || cli.claims("frobnicate") {os.exit(1)}
	result := cli.run({"status", "--scope", "nowhere"}, "/", "")
	defer cli.outcome_destroy(&result)
	if result.code != 1 || result.err != "package: scope must be project or user\n" {os.exit(1)}
	state, reason := view.classify(true, .None, 1, true, 0)
	if state != .Ready || reason != .None {os.exit(1)}
}
