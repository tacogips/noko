// Must fail to compile. valid_account is private to the package, so a
// consumer cannot reach it. The gate requires the failure to name the symbol.
package main

import gm "../../../odin/connectors/gmail"

main :: proc() {
	_ = gm.valid_account("acct1")
}
