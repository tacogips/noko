package google_service_consumer

import "core:strings"
import "core:testing"
import admin "../../odin/connectors/googleservice/admin"
import deleter "../../odin/connectors/googleservice/deleter"
import reader "../../odin/connectors/googleservice/reader"
import spec "../../odin/connectors/googleservice/spec"
import wire "../../odin/connectors/googleservice/wire"
import writer "../../odin/connectors/googleservice/writer"
import guides "../../odin/guides"

Oracle :: struct {
	suffix: string,
	role: spec.Role,
	method: spec.Method,
	host, path, query, body: string,
	fields: spec.Fields,
}

RESOURCE :: "cloudresourcemanager.googleapis.com"
USAGE :: "serviceusage.googleapis.com"
KEYS :: "apikeys.googleapis.com"
BILLING :: "cloudbilling.googleapis.com"
QUOTA :: "/v1beta1/projects/p1/services/api.example/consumerQuotaMetrics"
OVERRIDES :: QUOTA + "/example.com%2Fmetric/limits/limit%2Fname/consumerOverrides"
KEY_COLLECTION :: "/v2/projects/p1/locations/global/keys"
RESTRICTIONS :: `{"restrictions":{"apiTargets":[{"service":"api.example"}]}}`

@(test)
requests :: proc(t: ^testing.T) {
	expected := [?]Oracle{
		{"projects.list", .Reader, .Get, RESOURCE, "/v3/projects:search", "", "", {}},
		{"projects.get", .Reader, .Get, RESOURCE, "/v3/projects/p1", "", "", {.Project}},
		{"services.list", .Reader, .Get, USAGE, "/v1/projects/p1/services", "filter=state%3AENABLED&fields=services%28name%2Cstate%29%2CnextPageToken&pageSize=50", "", {.Project}},
		{"services.get", .Reader, .Get, USAGE, "/v1/projects/p1/services/api.example", "fields=state", "", {.Project, .Service}},
		{"keys.list", .Reader, .Get, KEYS, KEY_COLLECTION, "", "", {.Project}},
		{"keys.get", .Reader, .Get, KEYS, KEY_COLLECTION + "/key1", "", "", {.Project, .Key}},
		{"iam.test", .Reader, .Post, RESOURCE, "/v3/projects/p1:testIamPermissions", "", `{"permissions":["resourcemanager.projects.get","serviceusage.services.list"]}`, {.Project, .Permissions}},
		{"quotas.list", .Reader, .Get, USAGE, QUOTA, "", "", {.Project, .Service}},
		{"overrides.list", .Reader, .Get, USAGE, OVERRIDES, "", "", {.Project, .Service, .Metric, .Limit}},
		{"services.enable", .Writer, .Post, USAGE, "/v1/projects/p1/services/api.example:enable", "", "{}", {.Project, .Service}},
		{"overrides.create", .Writer, .Post, USAGE, OVERRIDES, "", `{"overrideValue":"0"}`, {.Project, .Service, .Metric, .Limit, .Value}},
		{"overrides.update", .Writer, .Patch, USAGE, OVERRIDES + "/override1", "updateMask=overrideValue", `{"overrideValue":"0"}`, {.Project, .Service, .Metric, .Limit, .Override, .Value}},
		{"overrides.delete", .Deleter, .Delete, USAGE, OVERRIDES + "/override1", "", "", {.Project, .Service, .Metric, .Limit, .Override}},
		{"keys.create", .Writer, .Post, KEYS, KEY_COLLECTION, "", RESTRICTIONS, {.Project, .Service}},
		{"keys.restrict", .Writer, .Patch, KEYS, KEY_COLLECTION + "/key1", "updateMask=restrictions", RESTRICTIONS, {.Project, .Key, .Service}},
		{"projects.delete", .Deleter, .Delete, RESOURCE, "/v3/projects/p1", "", "", {.Project}},
		{"projects.restore", .Deleter, .Post, RESOURCE, "/v3/projects/p1:undelete", "", "", {.Project}},
		{"keys.delete", .Deleter, .Delete, KEYS, KEY_COLLECTION + "/key1", "", "", {.Project, .Key}},
		{"keys.restore", .Deleter, .Post, KEYS, KEY_COLLECTION + "/key1:undelete", "", "", {.Project, .Key}},
		{"billing.get", .Admin, .Get, BILLING, "/v1/projects/p1/billingInfo", "", "", {.Project}},
		{"billing.link", .Admin, .Put, BILLING, "/v1/projects/p1/billingInfo", "", `{"billingAccountName":"billingAccounts/b1"}`, {.Project, .Billing_Account}},
		{"billing.unlink", .Admin, .Put, BILLING, "/v1/projects/p1/billingInfo", "", `{"billingAccountName":""}`, {.Project}},
	}
	values := [spec.Field]string{
		.Project = "p1", .Service = "api.example", .Key = "key1", .Metric = "example.com/metric",
		.Limit = "limit/name", .Override = "override1", .Value = "0",
		.Permissions = "resourcemanager.projects.get,serviceusage.services.list", .Billing_Account = "b1",
	}
	Build :: proc(spec.ID, ^spec.Operands, ^wire.Storage) -> (wire.Request, bool)
	builders := [spec.Role]Build{
		.Invalid = nil, .Reader = reader.build, .Writer = writer.build, .Deleter = deleter.build, .Admin = admin.build,
	}
	testing.expect_value(t, spec.COUNT, len(expected))
	help_buffer: [8192]u8
	family_help, has_help := guides.google_service_help(help_buffer[:])
	testing.expect(t, has_help)
	guide, found := guides.find("connector")
	testing.expect(t, found)
	for item, index in expected {
		testing.expectf(t, strings.contains(guide.body, item.suffix), "missing guide operation %s", item.suffix)
		row := spec.at(index)
		testing.expect_value(t, row.suffix, item.suffix)
		testing.expect(t, strings.contains(family_help, item.suffix))
		testing.expect(t, strings.has_prefix(row.qualified, "noko.connector.google-service."))
		testing.expect(t, strings.has_suffix(row.qualified, item.suffix))
		testing.expect_value(t, row.grant, item.suffix)
		testing.expect_value(t, row.role, item.role)
		testing.expect_value(t, row.fields, item.fields)
		testing.expect_value(t, row, spec.select(1, item.suffix))
		args: spec.Operands
		for field in spec.Field {
			if field in item.fields {testing.expect(t, spec.set_field(&args, field, values[field]))}
		}
		storage: wire.Storage
		for build, role in builders {
			if build == nil {continue}
			request, ok := build(row.id, &args, &storage)
			testing.expectf(t, ok == (role == item.role), "%s under %v", item.suffix, role)
			if role != item.role {
				testing.expect_value(t, request, wire.Request{})
				continue
			}
			testing.expect_value(t, request, wire.Request{item.host, item.path, item.query, item.body, item.method})
		}
	}
	testing.expect_value(t, spec.at(-1).id, spec.ID.Invalid)
	testing.expect_value(t, spec.at(len(expected)).id, spec.ID.Invalid)
	testing.expect_value(t, spec.select(2, "projects.list").id, spec.ID.Invalid)
	testing.expect_value(t, spec.select(1, "keys.keyString").id, spec.ID.Invalid)
}

@(test)
closed_parser :: proc(t: ^testing.T) {
	selection, ok := spec.parse({"projects.list", "--account", "demo", "--grant", "projects.list"})
	testing.expect(t, ok)
	testing.expect_value(t, selection.id, spec.ID.Projects_List)
	testing.expect_value(t, selection.mode, spec.Mode.Read)
	for args in ([][]string{
		{"projects.list", "--grant", "projects.list"},
		{"projects.list", "--account", "demo", "--account", "demo", "--grant", "projects.list"},
		{"projects.list", "--account", "demo", "--grant", "projects.list", "--project", "p1"},
		{"projects.restore", "--account", "demo", "--grant", "projects.delete", "--project", "p1", "--plan"},
		{"projects.delete", "--account", "demo", "--grant", "projects.delete", "--project", "p1"},
		{"projects.delete", "--account", "demo", "--grant", "projects.delete", "--project", "../a", "--plan"},
		{"iam.test", "--account", "demo", "--grant", "iam.test", "--project", "p1", "--permissions", "x,x"},
		{"overrides.list", "--account", "demo", "--grant", "overrides.list", "--project", "p1", "--service", "a", "--metric", "a%2Fb", "--limit", "x"},
		{"overrides.create", "--account", "demo", "--grant", "overrides.create", "--project", "p1", "--service", "a", "--metric", "m", "--limit", "l", "--value", "9223372036854775808", "--plan"},
	}) {
		refused, accepted := spec.parse(args)
		testing.expectf(t, !accepted && refused == {}, "refuse %v", args)
	}
}

@(test)
help_buffers :: proc(t: ^testing.T) {
	out: [8192]u8
	text, ok := guides.google_service_help(out[:], .Projects_List)
	testing.expect(t, ok)
	testing.expect_value(t, text, "noko connector google-service projects.list --account NAME --grant projects.list\n  Search for projects\n")
	help, full := guides.google_service_help(out[:])
	testing.expect(t, full)
	short, short_ok := guides.google_service_help(out[:len(help)-1])
	testing.expect(t, !short_ok)
	testing.expect_value(t, short, "")
}

@(test)
bounded_pages :: proc(t: ^testing.T) {
	state: reader.Pages
	buffer: [wire.MAX_QUERY_BYTES]u8
	decision, query := reader.page(&state, 25, "abc+/=", buffer[:])
	testing.expect_value(t, decision, reader.Page_Decision.More)
	testing.expect_value(t, query, "pageToken=abc%2B%2F%3D")
	duplicate, _ := reader.page(&state, 25, "abc+/=", buffer[:])
	testing.expect_value(t, duplicate, reader.Page_Decision.Invalid)
	excess, _ := reader.page(&state, 76, "", buffer[:])
	testing.expect_value(t, excess, reader.Page_Decision.Invalid)
	testing.expect_value(t, state.items, 25)
	complete, _ := reader.page(&state, 75, "", buffer[:])
	testing.expect_value(t, complete, reader.Page_Decision.Complete)
	testing.expect_value(t, state.items, 100)
	extra, _ := reader.page(&state, 0, "", buffer[:])
	testing.expect_value(t, extra, reader.Page_Decision.Invalid)
}

@(test)
enabled_query_survives_continuations :: proc(t: ^testing.T) {
	base :: "filter=state%3AENABLED&fields=services%28name%2Cstate%29%2CnextPageToken&pageSize=50"
	state: reader.Pages
	buf: [1024]u8
	first, query := reader.page(&state, 50, "abc+/=", buf[:], base)
	testing.expect_value(t, first, reader.Page_Decision.More)
	testing.expect_value(t, query, base + "&pageToken=abc%2B%2F%3D")
	second, query2 := reader.page(&state, 2, "next", buf[:], base)
	testing.expect_value(t, second, reader.Page_Decision.More)
	testing.expect_value(t, query2, base + "&pageToken=next")
	for project in ([]string{"demo-project", "0", "01", "+1", "9223372036854775808"}) {
		_, accepted := spec.parse({"services.list", "--account", "demo", "--grant", "services.list", "--project", project})
		testing.expectf(t, !accepted, "reject invalid project number %q", project)
	}
	_, ok := spec.parse({"services.list", "--account", "demo", "--grant", "services.list", "--project", "123456789"})
	testing.expect(t, ok)
}
