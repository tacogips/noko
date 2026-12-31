#+build darwin
package main

import "core:os"
import local "../desktopdelivery/local"

main :: proc() {
	if !local.deskproof_serve() do os.exit(1)
}
