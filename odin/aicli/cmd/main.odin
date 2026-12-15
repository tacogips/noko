package main

// Thin executable for `noko ai run`. All behaviour lives in package aicli.

import "core:os"
import aicli ".."

main :: proc() {
	os.exit(aicli.process_main(os.args))
}
