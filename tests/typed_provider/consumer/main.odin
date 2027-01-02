#+build darwin
package main

import "core:os"
import aicli "../../../odin/aicli"
import "../../../odin/httpturns"
import "../../../odin/publicturns"

main :: proc() {
 if len(os.args) < 2 { os.exit(90) }
 action := os.args[1]
 if !publicturns.typed_fixture_prepare(action) { os.exit(91) }
 if action != "uninstalled" {
  if handled, _ := publicturns.enter(); handled { os.exit(92) }
  if !httpturns.public_decision_installed() { os.exit(94) }
 }
 code := aicli.process_main(os.args[1:])
 if !publicturns.typed_fixture_finish() { os.exit(93) }
 os.exit(code)
}
