#+build darwin
package main

import "core:os"
import jobs "../desktopjobs"

main :: proc() {
	os.exit(0 if jobs.deskproof_serve() else 1)
}
