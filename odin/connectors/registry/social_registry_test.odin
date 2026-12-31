#+test
package connector_registry

import "core:testing"
import ga "../googleanalytics/spec"

@(private)
shipped_social_inventory_and_selectors :: proc(t: ^testing.T) {
	families, valid := social_families()
	if !testing.expect(t, valid) {return}

	// Pin the shipped executable counts. The historical parity gate also
	// tracks operations whose native lifecycles are still open.
	counts := [Social_Family]int{
		.Invalid = 0,
		.Google_Analytics = 251, .Google_Marketing = 42, .Instagram = 54,
		.Meta_Marketing = 30, .Thread = 37, .TikTok_Business = 9, .X = 65, .YouTube = 11,
	}
	for family in Social_Family {
		if family == .Invalid {continue}
		name := social_family_name(family)
		row, found := find(name)
		if !testing.expectf(t, found && row != nil && row == families[family], "missing shipped family %s", name) {continue}
		testing.expectf(t, len(row.operations) == counts[family],
			"%s has %d operations, expected %d", name, len(row.operations), counts[family])
	}

	for fixture in ([?]struct {
		family:    Social_Family,
		words:     []string,
		operation: string,
	}{
		{.Meta_Marketing, {"auth"}, ""},
		{.Meta_Marketing, {"broker"}, ""},
		{.Meta_Marketing, {"broker-install-decision"}, ""},
		{.Meta_Marketing, {"plan", "reconcile"}, "plan.reconcile"},
		{.Meta_Marketing, {"catalog", "list"}, ""},
		{.Meta_Marketing, {"health"}, ""},
		{.Meta_Marketing, {"version"}, ""},
		{.Meta_Marketing, {"ads", "campaigns", "list"}, "ads.campaigns.list"},
		{.TikTok_Business, {"auth"}, ""},
		{.TikTok_Business, {"catalog", "show"}, ""},
		{.TikTok_Business, {"config", "validate"}, ""},
		{.TikTok_Business, {"campaigns", "list"}, "campaigns.list"},
	}) {
		family := families[fixture.family]
		if family == nil {continue} // Reported by the inventory check above.
		matches := 0
		for command in family.social.commands {
			if social_words_match(fixture.words, command.words) {
				testing.expect_value(t, len(command.words), len(fixture.words))
				testing.expect_value(t, command.operation, fixture.operation)
				matches += 1
			}
		}
		testing.expectf(t, matches == 1, "%s selector %v matched %d commands", family.id, fixture.words, matches)
	}

	analytics := families[.Google_Analytics]
	if analytics == nil {return}
	for i in 1..=ga.ROW_COUNT {
		spec := ga.get(ga.ID(i))
		if spec.supported {continue}
		for row, index in analytics.operations {
			testing.expectf(t, row.id != spec.name && analytics.social.operations[index].id != spec.qualified,
				"schema-only operation %s is exposed", spec.qualified)
		}
	}
}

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
