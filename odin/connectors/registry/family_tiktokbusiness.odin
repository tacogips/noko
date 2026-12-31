package connector_registry

import "base:runtime"
import "core:fmt"
import spec "../tiktokbusiness/spec"

@(private = "file")
TIKTOK_GUIDE :: `TikTok Business v1.3

Use auth login --account ALIAS --role reader|writer with the private login packet on stdin.
The owner-approved policy pins exact operations, advertisers, scope and file roots.
Use auth status or auth logout with the same account and role.
TikTok Business has no native refresh; import a replacement through auth login.

catalog show lists the native inventory. config validate checks a private legacy profile file offline.
--profile is an alias for --account. Legacy environment credential names are never resolved.
Use the canonical dotted operation name for all grants, including with separate operation words.
A report file needs its exact path as --input and --read-grant and an explicit --advertiser-id.
All providers use business-api.tiktok.com/open_api/v1.3/.
Status update preview is local. Apply requires --apply ID --confirm DIGEST --confirm-status STATUS.
Use --status ID to inspect an authenticated local receipt. An uncertain send stays fenced.
See docs/connectors/tiktokbusiness.md for setup and saved workflow examples.
`

@(private = "file")
tiktok_hosts := [1]string{spec.HOST}
@(private = "file")
tiktok_operations: [len(spec.ROWS)]Operation
@(private = "file")
tiktok_metadata: [len(spec.ROWS)]Social_Operation
@(private = "file")
tiktok_local_commands := [?]Social_Command{
	{{"auth"}, ""},
	{{"catalog", "show"}, ""},
	{{"config", "validate"}, ""},
}
@(private = "file")
tiktok_commands: [len(spec.ROWS)+len(tiktok_local_commands)]Social_Command
@(private = "file")
tiktok_syntax: [len(spec.ROWS)][768]u8
@(private = "file")
tiktok_examples: [len(spec.ROWS)][768]u8
@(private = "file")
tiktok_social := Social_Metadata{operations = tiktok_metadata[:], commands = tiktok_commands[:], guide = TIKTOK_GUIDE}
@(private = "file")
tiktok_family := Family{
	id = spec.FAMILY, title = "TikTok Business", hosts = tiktok_hosts[:],
	credential_hosts = tiktok_hosts[:], credential_header = "Access-Token",
	operations = tiktok_operations[:], social = &tiktok_social,
}

@(init, private = "file")
register_tiktokbusiness :: proc "contextless" () {
	context = runtime.default_context()
	for row, i in spec.ROWS {
		example, syntax, account, role := "--advertiser-id 123", row.syntax, "br", "reader"
		effects: bit_set[Social_Effect; u8] = {.Reads_Profile, .Network}
		rights := "Exact operation grant and an approved reader alias for the advertiser"
		effect := Effect.Read
		result := Social_Result.Json
		if row.role == .Writer {
			account, role, effect = "bw", "writer", .Write
			example = "--advertiser-id 123 --resource-id 456 --resource-family MANUAL --status DISABLE --plan"
			syntax = " --advertiser-id ID --resource-id ID --resource-family MANUAL --status ENABLE|DISABLE [--after-receipt ID] (--plan | --apply ID --confirm DIGEST --confirm-status STATUS); or --status ID"
			rights = "Exact writer operation grant, approved advertiser, one unused preview and matching status assertion"
			effects += {.Reads_Store, .Writes_Store}
			result = .Report
		} else if row.id == .Advertisers_List {
			example = "--related-grant advertisers.list@app"
			syntax = "--related-grant advertisers.list@APP"
			rights = "Exact reader grant and separately bound advertisers.list application secret alias"
		} else if row.id == .Reports_Integrated {
			syntax = "--request JSON | --advertiser-id ID --input FILE --read-grant FILE"
			example = `--request '{"advertiser_id":"123","start_date":"2025-01-01","end_date":"2025-01-31","data_level":"AUCTION_ADVERTISER","dimensions":["advertiser_id"],"metrics":["spend"]}'`
			rights = "Exact reader grant and, for a request file, exact private path grant and advertiser"
			effects += {.Reads_Local}
		}
		tiktok_operations[i] = {row.name, effect, role}
		tiktok_metadata[i] = {
			id = row.qualified, name = row.name,
			syntax = fmt.bprintf(tiktok_syntax[i][:], "noko connector %s %s --account ALIAS --grant %s %s", spec.FAMILY, row.name, row.name, syntax),
			example = fmt.bprintf(tiktok_examples[i][:], "noko connector %s %s --account %s --grant %s %s", spec.FAMILY, row.name, account, row.name, example),
			effects = effects, effect = row.help, rights = rights, result = result,
			limits = "8 MiB response; 64 KiB request; pages 1–1000000, size 1–1000; at most 100 resource IDs; at most three attempts",
		}
		tiktok_commands[i] = {row.words, row.name}
	}
	copy(tiktok_commands[len(spec.ROWS):], tiktok_local_commands[:])
	add(&tiktok_family)
}
