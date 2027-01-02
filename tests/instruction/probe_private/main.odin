// This package must not compile. Admission helpers are private to sendcli and
// SQLite handles are private to the inbox store.
package main

import "../../../odin/sendcli"
import inbox "../../../odin/instruction/store"

main :: proc() {
	_ = sendcli.select_grant
	_ = sendcli.verify
	_ = sendcli.consume
	_ = sendcli.run_literal
	_ = inbox.exec
	_ = inbox.schema
}
