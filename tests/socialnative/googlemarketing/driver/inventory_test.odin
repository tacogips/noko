package googlemarketing_fixture

import "core:testing"
import marketing "../../../../odin/connectors/googlemarketing"
import spec "../../../../odin/connectors/googlemarketing/spec"
import soc "../../../../odin/connectors/socialauth"
import registry "../../../../odin/connectors/registry"

@(test)
registration_and_scope_inventory :: proc(t: ^testing.T) {
	family, registered := registry.find("google-marketing")
	if !testing.expect(t, registered && family != nil) {return}
	if !testing.expect(t, family.social != nil) {return}
	testing.expect_value(t, len(family.operations), 42)
	testing.expect_value(t, len(family.social.operations), 42)
	prepare_selectors := 0
	for command in family.social.commands {
		if len(command.words) == 0 || command.words[0] != "prepare-login" {continue}
		prepare_selectors += 1
		testing.expect_value(t, len(command.words), 1)
		testing.expect_value(t, command.operation, "")
	}
	testing.expect_value(t, prepare_selectors, 1)
	for entry, i in family.social.operations {
		testing.expect(t, entry.name != "prepare-login")
		id := spec.resolve(entry.name)
		testing.expect(t, id != .Invalid)
		row := spec.get(id)
		testing.expect_value(t, row.qualified, entry.id)
		testing.expect_value(t, family.operations[i].id, entry.name)
		profile, origin := marketing.profile(row)
		right := soc.Right{soc.Operation(id), entry.name}
		testing.expect(t, marketing.catalog(profile, origin, right))
		testing.expect(t, !marketing.catalog(profile, origin, soc.Right{soc.Operation(id), "unrelated"}))
	}
	testing.expect_value(t, spec.resolve("adsense.ad-units"), spec.ID.Invalid)
	testing.expect_value(t, spec.resolve("trends.api"), spec.ID.Invalid)
}
