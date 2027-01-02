// Only the cache command of noko, so that a mutant of the cache needs no second
// noko build. It passes its borrowed arguments on.
package main

import "../../../odin/cachecli"
import "core:os"

main :: proc() {
	if len(os.args) < 2 || os.args[1] != "cache" {os.exit(2)}
	os.exit(cachecli.process_main(os.args[2:]))
}
