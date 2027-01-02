// External consumer of the public catalog and adapter surface.
package main

import configprofiles "../../../odin/configprofiles"
import localconfig "../../../odin/localconfig"

main :: proc() {
	initial: localconfig.Catalog
	localconfig.catalog_initial(&initial)
	next: localconfig.Catalog
	input := localconfig.Catalog_Input{op = .Switch, expected_revision = 0, expected_profile = "default", name = "default"}
	assert(localconfig.decide_catalog(&initial, input, 0, &next) == .None && next.revision == 1)
	assert(configprofiles.grant_field(configprofiles.grant_of("read")) == "configuration")
}
