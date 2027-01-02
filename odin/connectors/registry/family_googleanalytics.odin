package connector_registry

import "base:runtime"
import "core:fmt"
import ga "../googleanalytics/spec"

@(private)
googleanalytics_operations: [ga.ROW_COUNT]Operation
@(private)
googleanalytics_social_operations: [ga.ROW_COUNT]Social_Operation
@(private)
googleanalytics_help_syntax: [ga.ROW_COUNT][512]u8
@(private)
googleanalytics_help_example: [ga.ROW_COUNT][512]u8
@(private)
googleanalytics_help_rights: [ga.ROW_COUNT][512]u8
@(private)
googleanalytics_help_limits: [ga.ROW_COUNT][256]u8

@(private)
googleanalytics_meta := Social_Metadata{
	guide = `Google Analytics and Tag Manager use separately approved reader, writer and administrative accounts.
Use an exact operation grant and a configured private account. Run auth --help for account setup.
Run graphql --help for schema and document syntax. Schema, catalog, scopes, version and health are local.
Effects use --plan and then --apply ID --confirm DIGEST with exactly the same operands.
Delete operations also require --allow-delete and apply requires --confirm-name RESOURCE.
Use --status ID with current authority to inspect a durable or uncertain delivery.
`,
	commands = []Social_Command{
		{[]string{"auth"}, ""},
		{[]string{"catalog"}, ""},
		{[]string{"graphql"}, ""},
		{[]string{"health"}, ""},
		{[]string{"scopes"}, ""},
		{[]string{"version"}, ""},
	},
}

@(private)
googleanalytics_family := Family{
	id = ga.FAMILY, title = "Google Analytics",
	hosts = []string{"analyticsadmin.googleapis.com", "analyticsdata.googleapis.com", "tagmanager.googleapis.com"},
	credential_hosts = []string{"analyticsadmin.googleapis.com", "analyticsdata.googleapis.com", "tagmanager.googleapis.com"},
	credential_header = "Authorization", credential_prefix = "Bearer ",
	social = &googleanalytics_meta,
}

@(init)
@(private)
googleanalytics_register :: proc "contextless" () {
	context = runtime.default_context()
	count := 0
	// Sort the executable projection without changing the frozen IDs.
	for i in 1..=ga.ROW_COUNT {
		row := ga.get(ga.ID(i))
		if !row.supported do continue
		effect := Effect.Read
		effect_text := "Read pinned provider data"
		right := "exact Reader account and operation grant"
		mode := ""
		flags := ""
		effects := bit_set[Social_Effect; u8]{.Reads_Profile, .Network}
		if row.role == .Admin do right = "exact Admin account and operation grant"
		if row.effect != .Read {
			effect = .Write
			effect_text = "Preview, submit once, or reopen private receipt"
			mode = " (--plan | --apply ID --confirm DIGEST)"
			effects += {.Reads_Store, .Writes_Store}
			if row.role == .Writer do right = "exact Writer account and operation grant"
		}
		if row.effect == .Delete {
			effect = .Delete
			right = "exact Admin account, operation grant, --allow-delete, and apply-time --confirm-name"
			flags = " --allow-delete"
			mode = " (--plan | --apply ID --confirm DIGEST --confirm-name RESOURCE)"
		}
		syntax := fmt.bprintf(googleanalytics_help_syntax[count][:], "noko connector %s %s --account ALIAS --grant %s%s %s%s",
			ga.FAMILY, row.name, row.name, flags, row.syntax, mode)
		example := fmt.bprintf(googleanalytics_help_example[count][:], "noko connector %s%s", row.example, flags)
		rights := fmt.bprintf(googleanalytics_help_rights[count][:], "%s. Policy must cover exact target and %s.", right, ga.host(row.service))
		limits := fmt.bprintf(googleanalytics_help_limits[count][:], "64 KiB request; 8 MiB reply; page size ceiling %d (zero forbids pageSize).",
			row.bounds.page_size)
		result := Social_Operation{row.qualified, row.name, syntax, example, "", effects, effect_text, rights, limits, .Json}
		item := Operation{row.name, effect, right}
		at := count
		for at > 0 && googleanalytics_operations[at-1].id > item.id {
			googleanalytics_operations[at] = googleanalytics_operations[at-1]
			googleanalytics_social_operations[at] = googleanalytics_social_operations[at-1]
			at -= 1
		}
		googleanalytics_operations[at], googleanalytics_social_operations[at] = item, result
		count += 1
	}
	googleanalytics_family.operations = googleanalytics_operations[:count]
	googleanalytics_meta.operations = googleanalytics_social_operations[:count]
	add(&googleanalytics_family)
}
