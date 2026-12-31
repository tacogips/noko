#+test
package connector_registry

import "core:testing"

@(private)
social_registration_rejects_drift_and_selector_collisions :: proc(t: ^testing.T) {
	operations := [?]Operation{{"account_me", .Read, "reader"}}
	rows := [?]Social_Operation{{
		id = "noko.connector.x.account_me", name = "account_me",
		syntax = "noko connector x account_me --account NAME --grant account_me --select FIELDS",
		example = "noko connector x account_me --account xr --grant account_me --select id",
		effects = {.Reads_Store, .Network}, effect = "read the selected profile fields",
		rights = "reader and exact account_me grant", limits = "one response", result = .Json,
	}}
	commands := [?]Social_Command{
		{words = {"auth", "status"}},
		{words = {"account", "me"}, operation = "account_me"},
	}
	meta := Social_Metadata{operations = rows[:], commands = commands[:], guide = "Synthetic fixture"}
	family := Family{
		id = "x", title = "Fixture", hosts = {"provider.example.invalid"},
		operations = operations[:], social = &meta,
	}
	reg: Table
	table_add(&reg, &family)
	testing.expect_value(t, table_validate(&reg), Registry_Error.None)
	rows[0].id = "noko.connector.youtube.account_me"
	testing.expect_value(t, table_validate(&reg), Registry_Error.Bad_Operation)
	rows[0].id = "noko.connector.x.account_me"
	rows[0].result = .Invalid
	testing.expect_value(t, table_validate(&reg), Registry_Error.Bad_Operation)
	rows[0].result = .Json
	commands[1].operation = "posts"
	testing.expect_value(t, table_validate(&reg), Registry_Error.Bad_Operation)
	commands[1].operation = "account_me"
	commands[1].words = {"account_me", "extra"}
	testing.expect_value(t, table_validate(&reg), Registry_Error.Bad_Operation)
	commands[1].words = {"auth", "status", "extra"}
	testing.expect_value(t, table_validate(&reg), Registry_Error.Bad_Operation)
	commands[1].words = {"account", "me"}
	family.social = nil
	testing.expect_value(t, table_validate(&reg), Registry_Error.Bad_Operation)
}
