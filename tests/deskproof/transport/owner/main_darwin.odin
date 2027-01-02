#+build darwin
package main

import "core:os"
import "../appservice"

main :: proc() {
	if !appservice.deskproof_serve() do os.exit(1)
}
