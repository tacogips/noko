package socialnative_consumer

import "core:strings"
import "core:testing"
import ga "../../../odin/connectors/googleanalytics/spec"
import registry "../../../odin/connectors/registry"
import guides "../../../odin/guides"
import operator "../../../odin/operator"

@(test)
social_projection_joins_the_production_registry :: proc(t: ^testing.T) {
	// These names and order are independent of the registration implementation.
	expected := [?]struct {id, probe: string}{
		{"google-analytics", "ga_account"},
		{"google-marketing", "google-ads.agency-search"},
		{"instagram", "media.list"},
		{"meta-marketing", "ads.campaigns.list"},
		{"thread", "me"},
		{"tiktok-business", "campaigns.list"},
		{"x", "account_me"},
		{"youtube", "videos"},
	}
	testing.expect_value(t, registry.validate(), registry.Registry_Error.None)
	testing.expect_value(t, operator.count(), 181)
	testing.expect_value(t, operator.service_count(), 36)
	_, old_end := operator.service_at(36)
	testing.expect(t, !old_end)
	root_buf: [operator.ROOT_BUF_CAP]u8
	root, root_ok := operator.render_root(root_buf[:])
	if !root_ok {testing.fail_now(t, "root help did not fit")}
	sorted: [registry.MAX_FAMILIES]^registry.Family
	count := registry.all(sorted[:])
	testing.expect(t, count >= len(expected))
	index := 0
	exchanges := 0
	for fixture in expected {
		family, found := registry.find(fixture.id)
		if !found || family.social == nil {
			testing.fail_now(t, "missing complete production family")
		}
		guide_buf: [guides.RENDER_CAP]u8
		guide, rendered := guides.render_social(registry.social_family(fixture.id), guide_buf[:])
		testing.expect(t, rendered && strings.contains(guide, "--help --operations") &&
			strings.contains(guide, "--help --operation") && strings.contains(guide, fixture.id))
		probe_found := false
		for op, i in family.operations {
			row := family.social.operations[i]
			entry, known := operator.social_at(index)
			if !known {testing.fail_now(t, "missing discovery operation")}
			testing.expect(t, entry.id == row.id && entry.index == 217 + index && entry.op == .Connector &&
				entry.group == .Connector && entry.grant == .Connector_Operation && entry.grant_text == op.id &&
				.Launches not_in entry.effect)
			from_id, matched := operator.social_lookup(entry.id)
			testing.expect(t, matched && from_id == entry)
			_, old_service := operator.service_lookup(entry.id)
			_, old_root := operator.lookup(entry.id)
			testing.expect(t, !old_service && !old_root && !strings.contains(string(root), entry.id))

			storage: [registry.SOCIAL_HELP_BLOCK_CAP]u8
			block, fits := operator.render_social(entry.id, storage[:])
			if !fits || len(block) == 0 {testing.fail_now(t, "missing operation help")}
			testing.expect(t, strings.count(string(block), entry.id) == 1 &&
				strings.contains(string(block), entry.syntax) && strings.contains(string(block), entry.example) &&
				strings.contains(string(block), entry.condition) && strings.contains(string(block), entry.limit) &&
				strings.contains(string(block), "    result:  "))
			if entry.id == "noko.connector.thread.oauth-exchange" {
				exchanges += 1
				testing.expect_value(t, entry.label, "oauth-exchange")
				testing.expect_value(t, entry.grant_text, "oauth-exchange")
				testing.expect_value(t, op.scope, "writer")
				testing.expect(t, entry.effect == {.Reads_Profile, .Writes_Profile, .Network} && entry.result == .Report)
				testing.expect(t, strings.contains(entry.syntax, "--client-id VALUE --redirect-uri VALUE"))
				testing.expect(t, strings.contains(string(block), "Approved Threads writer role.") &&
					strings.contains(string(block), "Protected inputs use the private channel.") &&
					strings.count(string(block), "    grant:   oauth-exchange\n") == 1 &&
					strings.contains(string(block), "    result:  report\n"))
			}
			size := len(block)
			exact, exact_ok := operator.render_social(entry.id, storage[:size])
			testing.expect(t, exact_ok && len(exact) == size)
			short, short_ok := operator.render_social(entry.id, storage[:size-1])
			testing.expect(t, !short_ok && len(short) == 0)
			if op.id == fixture.probe {probe_found = true}
			index += 1
		}
		testing.expect(t, probe_found)
	}
	testing.expect_value(t, exchanges, 1)
	testing.expect_value(t, index, 499)
	testing.expect_value(t, operator.social_count(), index)
	for i in ([?]int{-1, index, max(int)}) {
		entry, found := operator.social_at(i)
		testing.expect(t, !found && entry == {})
	}
}

@(test)
social_discovery_excludes_aliases_and_schema_only_names :: proc(t: ^testing.T) {
	for id in ([?]string{
		"", "noko.connector.x", "noko.connector.x.auth.login", "noko.connector.x.accountMe",
		"noko.connector.x.account_me ", "noko.connector.x.ACCOUNT_ME", "x.account_me",
		"noko.connector.tiktok-business.campaigns list", "noko.connector.thread.auth.login",
		"noko.connector.thread.oauth_exchange", "noko.connector.thread.oauth-exchange ",
		"noko.connector.instagram.publish.upload", "noko.connector.instagram.publish upload",
		"noko.connector.meta-marketing.ads.campaigns.delete", "noko.connector.meta-marketing.ads campaigns delete",
		"noko.connector.meta-marketing.ads.ad-sets.delete", "noko.connector.meta-marketing.ads ad-sets delete",
		"noko.connector.meta-marketing.ads.ads.delete", "noko.connector.meta-marketing.ads ads delete",
		"noko.connector.meta-marketing.ads.ad-creatives.delete", "noko.connector.meta-marketing.ads ad-creatives delete",
		"noko.connector.meta-marketing.graph.delete", "noko.connector.meta-marketing.graph delete",
		"noko.connector.meta-marketing.plan reconcile", "noko.connector.x.rules.validate",
		"noko.connector.google-analytics.ga_create_property", "noko.connector.google-analytics.gtm_publish_version",
		"noko.connector.google-analytics.ga_batch_get_account_access_bindings",
		"noko.connector.google-service.projects.list", "noko.connector.resend.emails.send",
	}) {
		expect_absent(t, id)
	}
	analytics_refused := 0
	for i in 1..=ga.ROW_COUNT {
		row := ga.get(ga.ID(i))
		if row.supported {continue}
		expect_absent(t, row.qualified)
		analytics_refused += 1
	}
	testing.expect_value(t, analytics_refused, 45)
	other_schema_only := [?]string{
		"noko.connector.google-marketing.adsense.ad-units", "noko.connector.google-marketing.trends.api",
		"noko.connector.x.articles.get", "noko.connector.x.lists.get", "noko.connector.x.lists.members",
		"noko.connector.x.lists.posts", "noko.connector.x.users.get",
	}
	for id in other_schema_only {expect_absent(t, id)}
	testing.expect_value(t, analytics_refused + len(other_schema_only), 52)
}

expect_absent :: proc(t: ^testing.T, id: string) {
	entry, found := operator.social_lookup(id)
	testing.expectf(t, !found && entry == {}, "unexpected operation lookup for %q", id)
	out: [256]u8
	block, rendered := operator.render_social(id, out[:])
	testing.expectf(t, !rendered && len(block) == 0, "unexpected small-buffer render for %q", id)
	full: [registry.SOCIAL_HELP_BLOCK_CAP]u8
	wide, fits := operator.render_social(id, full[:])
	testing.expectf(t, !fits && len(wide) == 0, "unexpected full-buffer render for %q", id)
}
