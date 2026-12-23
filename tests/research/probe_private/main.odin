// Must fail to build: internal helpers are not part of the public boundary.
package main

import store "../../../odin/research/store"
import "../../../odin/researchcli"

main :: proc() {
	_ = store.open_conn
	_ = researchcli.gather
}
