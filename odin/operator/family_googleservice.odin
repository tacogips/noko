package operator

import "core:strings"
import spec "../connectors/googleservice/spec"

@(private)
GOOGLE_SERVICE_COUNT :: spec.COUNT

@(private = "file")
GOOGLE_SERVICE_COMMAND :: "noko connector " + spec.FAMILY + " "
@(private = "file")
GOOGLE_SERVICE_ID :: "noko.connector." + spec.FAMILY + "."
@(private = "file")
GOOGLE_SERVICE_HELP :: GOOGLE_SERVICE_COMMAND + "--help"
@(private = "file")
GOOGLE_SERVICE_MUTATION :: " (--plan | --apply ID --confirm DIGEST)"
@(private = "file")
GOOGLE_SERVICE_AUTH :: "current Google Service "
@(private = "file")
GOOGLE_SERVICE_GRANT :: " account and exact grant shown in syntax"

@(private = "file")
Google_Service_Display :: struct {
	syntax, example: string,
}

// Static argv text keeps at and lookup allocation-free. Only presentation
// lives here; IDs, roles, grants, order and labels come from the spec.
@(private = "file", rodata)
google_service_display := #partial [spec.ID]Google_Service_Display{
	.Projects_List = {
		GOOGLE_SERVICE_COMMAND + "projects.list --account NAME --grant projects.list",
		GOOGLE_SERVICE_COMMAND + "projects.list --account cloud-read --grant projects.list",
	},
	.Projects_Get = {
		GOOGLE_SERVICE_COMMAND + "projects.get --account NAME --grant projects.get --project PROJECT",
		GOOGLE_SERVICE_COMMAND + "projects.get --account cloud-read --grant projects.get --project demo-project",
	},
	.Services_List = {
		GOOGLE_SERVICE_COMMAND + "services.list --account NAME --grant services.list --project NUMBER",
		GOOGLE_SERVICE_COMMAND + "services.list --account cloud-read --grant services.list --project 123456789",
	},
	.Services_Get = {
		GOOGLE_SERVICE_COMMAND + "services.get --account NAME --grant services.get --project PROJECT --service SERVICE",
		GOOGLE_SERVICE_COMMAND + "services.get --account cloud-read --grant services.get --project demo-project --service api.example",
	},
	.Keys_List = {
		GOOGLE_SERVICE_COMMAND + "keys.list --account NAME --grant keys.list --project NUMBER",
		GOOGLE_SERVICE_COMMAND + "keys.list --account cloud-read --grant keys.list --project 123456789",
	},
	.Keys_Get = {
		GOOGLE_SERVICE_COMMAND + "keys.get --account NAME --grant keys.get --project NUMBER --key KEY",
		GOOGLE_SERVICE_COMMAND + "keys.get --account cloud-read --grant keys.get --project 123456789 --key demo-key",
	},
	.IAM_Test = {
		GOOGLE_SERVICE_COMMAND + "iam.test --account NAME --grant iam.test --project PROJECT --permissions PERMISSIONS",
		GOOGLE_SERVICE_COMMAND + "iam.test --account cloud-read --grant iam.test --project demo-project --permissions resourcemanager.projects.get",
	},
	.Quotas_List = {
		GOOGLE_SERVICE_COMMAND + "quotas.list --account NAME --grant quotas.list --project NUMBER --service SERVICE",
		GOOGLE_SERVICE_COMMAND + "quotas.list --account cloud-read --grant quotas.list --project 123456789 --service api.example",
	},
	.Overrides_List = {
		GOOGLE_SERVICE_COMMAND + "overrides.list --account NAME --grant overrides.list --project NUMBER --service SERVICE --metric METRIC --limit LIMIT",
		GOOGLE_SERVICE_COMMAND + "overrides.list --account cloud-read --grant overrides.list --project 123456789 --service api.example --metric api.example/requests --limit per-day",
	},
	.Services_Enable = {
		GOOGLE_SERVICE_COMMAND + "services.enable --account NAME --grant services.enable --project NUMBER --service SERVICE" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "services.enable --account cloud-write --grant services.enable --project 123456789 --service api.example --plan",
	},
	.Overrides_Create = {
		GOOGLE_SERVICE_COMMAND + "overrides.create --account NAME --grant overrides.create --project NUMBER --service SERVICE --metric METRIC --limit LIMIT --value VALUE" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "overrides.create --account cloud-write --grant overrides.create --project 123456789 --service api.example --metric api.example/requests --limit per-day --value 20 --plan",
	},
	.Overrides_Update = {
		GOOGLE_SERVICE_COMMAND + "overrides.update --account NAME --grant overrides.update --project NUMBER --service SERVICE --metric METRIC --limit LIMIT --override OVERRIDE --value VALUE" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "overrides.update --account cloud-write --grant overrides.update --project 123456789 --service api.example --metric api.example/requests --limit per-day --override demo-override --value 20 --plan",
	},
	.Overrides_Delete = {
		GOOGLE_SERVICE_COMMAND + "overrides.delete --account NAME --grant overrides.delete --project NUMBER --service SERVICE --metric METRIC --limit LIMIT --override OVERRIDE" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "overrides.delete --account cloud-delete --grant overrides.delete --project 123456789 --service api.example --metric api.example/requests --limit per-day --override demo-override --plan",
	},
	.Keys_Create = {
		GOOGLE_SERVICE_COMMAND + "keys.create --account NAME --grant keys.create --project NUMBER --service SERVICE" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "keys.create --account cloud-write --grant keys.create --project 123456789 --service api.example --plan",
	},
	.Keys_Restrict = {
		GOOGLE_SERVICE_COMMAND + "keys.restrict --account NAME --grant keys.restrict --project NUMBER --service SERVICE --key KEY" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "keys.restrict --account cloud-write --grant keys.restrict --project 123456789 --service api.example --key demo-key --plan",
	},
	.Projects_Delete = {
		GOOGLE_SERVICE_COMMAND + "projects.delete --account NAME --grant projects.delete --project PROJECT" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "projects.delete --account cloud-delete --grant projects.delete --project demo-project --plan",
	},
	.Projects_Restore = {
		GOOGLE_SERVICE_COMMAND + "projects.restore --account NAME --grant projects.restore --project PROJECT" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "projects.restore --account cloud-delete --grant projects.restore --project demo-project --plan",
	},
	.Keys_Delete = {
		GOOGLE_SERVICE_COMMAND + "keys.delete --account NAME --grant keys.delete --project NUMBER --key KEY" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "keys.delete --account cloud-delete --grant keys.delete --project 123456789 --key demo-key --plan",
	},
	.Keys_Restore = {
		GOOGLE_SERVICE_COMMAND + "keys.restore --account NAME --grant keys.restore --project NUMBER --key KEY" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "keys.restore --account cloud-delete --grant keys.restore --project 123456789 --key demo-key --plan",
	},
	.Billing_Get = {
		GOOGLE_SERVICE_COMMAND + "billing.get --account NAME --grant billing.get --project PROJECT",
		GOOGLE_SERVICE_COMMAND + "billing.get --account cloud-admin --grant billing.get --project demo-project",
	},
	.Billing_Link = {
		GOOGLE_SERVICE_COMMAND + "billing.link --account NAME --grant billing.link --project PROJECT --billing-account BILLING_ACCOUNT" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "billing.link --account cloud-admin --grant billing.link --project demo-project --billing-account demo-billing --plan",
	},
	.Billing_Unlink = {
		GOOGLE_SERVICE_COMMAND + "billing.unlink --account NAME --grant billing.unlink --project PROJECT" + GOOGLE_SERVICE_MUTATION,
		GOOGLE_SERVICE_COMMAND + "billing.unlink --account cloud-admin --grant billing.unlink --project demo-project --plan",
	},
}

@(private = "file")
google_service_auth :: proc "contextless" (role: spec.Role) -> string {
	switch role {
	case .Invalid: return ""
	case .Reader: return GOOGLE_SERVICE_AUTH + "reader" + GOOGLE_SERVICE_GRANT
	case .Writer: return GOOGLE_SERVICE_AUTH + "writer" + GOOGLE_SERVICE_GRANT
	case .Deleter: return GOOGLE_SERVICE_AUTH + "deleter" + GOOGLE_SERVICE_GRANT
	case .Admin: return GOOGLE_SERVICE_AUTH + "admin" + GOOGLE_SERVICE_GRANT
	}
	return ""
}

// Check token boundaries before publishing either argv string. The typed
// parser and the independent tests cover operand meanings and examples.
@(private = "file")
google_service_argv_matches :: proc "contextless" (argv: string, d: spec.Descriptor) -> bool {
	tail := argv
	if !consume_prefix(&tail, GOOGLE_SERVICE_COMMAND) {return false}
	end := strings.index_byte(tail, ' ')
	if end < 0 || tail[:end] != d.suffix {return false}
	tail = tail[end:]
	if !consume_prefix(&tail, " --account ") {return false}
	end = strings.index_byte(tail, ' ')
	if end <= 0 {return false}
	tail = tail[end:]
	if !consume_prefix(&tail, " --grant ") {return false}
	end = strings.index_byte(tail, ' ')
	return (tail if end < 0 else tail[:end]) == d.grant
}

@(private = "file")
consume_prefix :: proc "contextless" (text: ^string, prefix: string) -> bool {
	if len(text^) < len(prefix) || text^[:len(prefix)] != prefix {return false}
	text^ = text^[len(prefix):]
	return true
}

@(private = "file")
ends_with :: proc "contextless" (text, suffix: string) -> bool {
	return len(text) >= len(suffix) && text[len(text) - len(suffix):] == suffix
}

@(private)
google_service_at :: proc "contextless" (index: int) -> (Entry, bool) {
	d := spec.at(index)
	if d.version != spec.VERSION || int(d.id) != index + 1 || d.id == .Invalid ||
	   int(d.id) >= len(google_service_display) || d.result == .Invalid ||
	   d.origin == .Invalid || d.method == .Invalid || d.help == "" || d.grant != d.suffix ||
	   len(d.qualified) <= len(GOOGLE_SERVICE_ID) ||
	   d.qualified[:len(GOOGLE_SERVICE_ID)] != GOOGLE_SERVICE_ID ||
	   d.qualified[len(GOOGLE_SERVICE_ID):] != d.suffix {
		return {}, false
	}
	display := google_service_display[d.id]
	condition := google_service_auth(d.role)
	if condition == "" || !google_service_argv_matches(display.syntax, d) ||
	   !google_service_argv_matches(display.example, d) ||
	   ends_with(display.syntax, GOOGLE_SERVICE_MUTATION) != d.mutation ||
	   ends_with(display.example, " --plan") != d.mutation {
		return {}, false
	}
	for other in 0 ..< GOOGLE_SERVICE_COUNT {
		if other != index && spec.at(other).suffix == d.suffix {
			return {}, false
		}
	}

	// A read can persist an OAuth refresh. Changes also use the local intent
	// store and may change the remote resource after separate confirmation.
	effect_in := "reads the private credential store; may save a refreshed credential; sends bounded Google requests"
	limit := "30 seconds; 1 MiB response body; 64 KiB JSON output"
	#partial switch d.id {
	case .Projects_List, .Services_List, .Keys_List, .Quotas_List, .Overrides_List:
		limit = "10 pages, 100 items; 30 seconds; 1 MiB per body; 64 KiB JSON output"
	case .IAM_Test:
		limit = "32 distinct permissions; 30 seconds; 1 MiB response body; 64 KiB JSON output"
	}
	if d.mutation {
		effect_in = "uses private credentials and intent records; may save a refreshed credential; sends at most one confirmed change"
		limit = "300-second plan; at most 150 polls in five minutes; 1 MiB per body; 64 KiB JSON output"
	}
	return {
		op = .Connector, id = d.qualified, group = .Connector, label = d.help,
		syntax = display.syntax, example = display.example,
		effect = {.Reads_Store, .Writes_Store, .Network}, effect_in = effect_in,
		grant = .Connector_Operation, grant_text = d.grant, condition = condition,
		offline = GOOGLE_SERVICE_HELP, limit = limit, result = .Json,
	}, true
}
