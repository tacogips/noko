package connector_googledocs

import "core:testing"
import "core:strings"
import registry "../registry"
import spec "spec"

@(test)
sheets_saved_rows_match_direct_and_registry :: proc(t: ^testing.T) {
	family, found := registry.find("googledocs")
	if !testing.expect(t, found) {return}
	seen: bit_set[spec.ID]
	for command, op in COMMANDS {
		if command.need.service != .Sheets {continue}
		id := spec.sheets_resolve(command.id)
		if !testing.expect(t, id != .Invalid && id not_in seen) {continue}
		seen += {id}
		row := spec.sheets_row(id)
		identity := spec.identity(id)
		all, required := options_of(op)
		testing.expect_value(t, command.host, spec.SHEETS_HOST)
		testing.expect_value(t, identity.effect, .Read if command.change == .None else .Change)
		testing.expect_value(t, identity.role, .Reader if command.need.access == .Reader else .Writer)
		for spelling, option in OPTION_NAMES {
			if option in EVERY {continue}
			matched: spec.Option
			for name, candidate in spec.SHEETS_NAMES {
				if name != "" && strings.has_prefix(spelling, "--") && spelling[2:] == name {
					matched = candidate
					break
				}
			}
			testing.expect_value(t, option in all, matched in (row.required + row.optional + row.one_of))
			testing.expect_value(t, option in required, matched in row.required)
			testing.expect_value(t, option in command.one_of, matched in row.one_of)
		}
		count := 0
		for entry in family.operations {
			if entry.id != command.id {continue}
			count += 1
			testing.expect_value(t, entry.effect, .Read if identity.effect == .Read else .Write)
			testing.expect_value(t, entry.scope, "https://www.googleapis.com/auth/spreadsheets.readonly"
				if identity.role == .Reader else "https://www.googleapis.com/auth/spreadsheets")
		}
		testing.expect_value(t, count, 1)
	}
	testing.expect_value(t, card(seen), 17)
	for id in spec.ID {
		testing.expect_value(t, spec.sheets_row(id).id != .Invalid, id in seen)
	}
}
