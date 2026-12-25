package main

// Thin executable for `noko ai run`. All behaviour lives in package aicli.

import "core:os"
import aicli ".."
import publicturns "../../publicturns"

main :: proc() {
	if handled, code := publicturns.enter(); handled { os.exit(code) }
	os.exit(aicli.process_main(os.args))
}
