package connector_registry

import spec "../googlemarketing/spec"

@(private = "file")
googlemarketing_operations: [len(spec.ROWS)-1]Operation

@(private = "file")
googlemarketing_social_operations: [len(spec.ROWS)-1]Social_Operation

@(private = "file")
googlemarketing_hosts := [?]string{
	"admob.googleapis.com", "adsense.googleapis.com", "analyticsdata.googleapis.com",
	"googleads.googleapis.com", "searchconsole.googleapis.com", "www.googleapis.com",
}

@(private = "file")
googlemarketing_commands := [?]Social_Command{
	{[]string{"auth"}, ""},
	{[]string{"capabilities"}, ""},
	{[]string{"catalog"}, ""},
	{[]string{"health"}, ""},
	{[]string{"prepare-login"}, ""},
	{[]string{"version"}, ""},
}

@(private = "file")
googlemarketing_social := Social_Metadata{
	operations = googlemarketing_social_operations[:],
	commands = googlemarketing_commands[:],
	guide = `Google Marketing provides Google Ads, AdSense, AdMob, Analytics Data and Search Console operations.
Use auth login, status, refresh or logout with --account ALIAS and --role ROLE.
The role selects the product, for example google-ads:reader or admob:reader.
Use prepare-login --help to prepare a private login packet offline.
Google sign-in uses a private owner policy and manual browser open.
Ads requests need a separate developer-token alias with the same product role and provider identity.
Use catalog or capabilities for local operation inventory. Health reports local availability.
Effects use --plan, then --apply APPLY_TOKEN --confirm DIGEST with the exact operands and target assertions.
Use --status INTENT to reopen the private receipt. Status requires the exact operation grant and status policy.
Use --offline-plan for a credential-free payload preview. AdMob NATIVE ad unit creation is local only.
For a manager link pass the client, admin developer and reader developer aliases in that order. Add the separate lookup reader grant.
After an ambiguous phase, inspect the receipt before attempting any change.
See docs/migration/googlemarketing.md for setup and saved workflows.
`,
}

@(private = "file")
googlemarketing_family := Family{
	id = spec.FAMILY, title = "Google Marketing", hosts = googlemarketing_hosts[:],
	credential_hosts = googlemarketing_hosts[:], credential_header = "Authorization", credential_prefix = "Bearer ",
	operations = googlemarketing_operations[:], social = &googlemarketing_social,
}

@(init, private = "file")
register_googlemarketing_family :: proc "contextless" () {
	for index in 0..<len(googlemarketing_operations) {
		row := spec.get(spec.ID(index + 1))
		rights := ""
		switch row.product {
		case .Ads:
			switch row.role {
			case .Reader: rights = "google-ads:reader, adwords scope, exact target, matching developer credential"
			case .Writer:
				rights = "google-ads:writer, adwords scope, exact target and matching developer credential"
				if row.effect == .Write {rights = "google-ads:writer, adwords scope, exact target, matching developer credential and --allow-paid"}
			case .Deleter: rights = "google-ads:deleter, adwords scope, exact customer and collection resource, matching developer credential"
			case .Admin: rights = "google-ads:admin, adwords scope, exact target and matching developer credential"
			case .Invalid:
			}
		case .AdSense: rights = "adsense:reader, adsense.readonly scope and exact account"
		case .AdMob: rights = "admob:reader, admob.readonly and admob.report scopes and exact account"
		case .Analytics_Data: rights = "analytics-data:reader, analytics.readonly scope and exact property"
		case .Search_Console: rights = "search-console:reader, webmasters.readonly scope and exact site and inspected URL where applicable"
		case .Invalid:
		}
		if row.shape == .Link {
			rights = "Manager and client Ads admin, exact separate Ads reader lookup, matching developer credential and both exact customers"
		}
		if row.effect == .Local_Plan {
			rights = "Exact local invocation grant. No credential or network authority"
		}
		permission: Effect = .Read
		fx: bit_set[Social_Effect; u8] = {.Reads_Store, .Network}
		bounds := "One request, 256 KiB request, 8 MiB response, 120 seconds total"
		if row.effect == .Local_Plan {fx = {}; bounds = "Local payload only, account, app and name up to 512 bytes"}
		if row.effect == .Write || row.effect == .Delete {
			permission = .Write if row.effect == .Write else .Delete
			fx += {.Writes_Store}
			bounds = "One request, 8 MiB response, 300-second approval and a single delivery attempt"
		}
		if row.shape == .Campaign {bounds = "1–500000000 budget micros, one atomic request and 8 MiB response"}
		if row.shape == .Link {bounds = "At most three phases, 8 MiB per response and 120 seconds total"}
		googlemarketing_operations[index] = {row.name, permission, row.name}
		googlemarketing_social_operations[index] = {
			id = row.qualified, name = row.name, syntax = row.syntax, example = row.example,
			effects = fx, effect = row.help, rights = rights, limits = bounds, result = .Json,
		}
	}
	add(&googlemarketing_family)
}
