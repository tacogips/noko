package main

// The Anydoc descriptor table stays private to the catalog, and the registration view
// is built by value. odin check must fail on TABLE.
import catalog "../../../odin/connectors/catalog"

main :: proc() {
	_ = catalog.TABLE
}
