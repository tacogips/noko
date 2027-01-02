#+test
package operator

import "core:strings"
import "core:testing"
import spec "../connectors/googleservice/spec"

// Independent of both operator presentation and the provider descriptor table.
@(private)
CONNECTOR_REFERENCE := [?]string{
	"noko.connector.google-service.projects.list",
	"noko.connector.google-service.projects.get",
	"noko.connector.google-service.services.list",
	"noko.connector.google-service.services.get",
	"noko.connector.google-service.keys.list",
	"noko.connector.google-service.keys.get",
	"noko.connector.google-service.iam.test",
	"noko.connector.google-service.quotas.list",
	"noko.connector.google-service.overrides.list",
	"noko.connector.google-service.services.enable",
	"noko.connector.google-service.overrides.create",
	"noko.connector.google-service.overrides.update",
	"noko.connector.google-service.overrides.delete",
	"noko.connector.google-service.keys.create",
	"noko.connector.google-service.keys.restrict",
	"noko.connector.google-service.projects.delete",
	"noko.connector.google-service.projects.restore",
	"noko.connector.google-service.keys.delete",
	"noko.connector.google-service.keys.restore",
	"noko.connector.google-service.billing.get",
	"noko.connector.google-service.billing.link",
	"noko.connector.google-service.billing.unlink",
}

@(test)
connector_examples_keep_exact_grants_roles_and_operands :: proc(t: ^testing.T) {
	roles := [22]string{
		"reader", "reader", "reader", "reader", "reader", "reader", "reader", "reader", "reader",
		"writer", "writer", "writer", "deleter", "writer", "writer", "deleter", "deleter", "deleter", "deleter",
		"admin", "admin", "admin",
	}
	modes := [22]spec.Mode{
		.Read, .Read, .Read, .Read, .Read, .Read, .Read, .Read, .Read, .Plan, .Plan,
		.Plan, .Plan, .Plan, .Plan, .Plan, .Plan, .Plan, .Plan, .Read, .Plan, .Plan,
	}
	root_storage: [ROOT_BUF_CAP]u8
	root, root_ok := render_root(root_storage[:])
	if !root_ok {testing.fail_now(t, "missing root index")}
	for id, i in CONNECTOR_REFERENCE {
		entry, ok := lookup(id)
		testing.expect(t, ok && entry.index == 159 + i && entry.op == .Connector && entry.group == .Connector)
		testing.expect_value(t, entry.result, Result.Json)
		suffix := id[len("noko.connector.google-service."):]
		testing.expect_value(t, entry.grant_text, suffix)
		testing.expect_value(t, entry.offline, "noko connector google-service --help")
		condition := strings.concatenate({"current Google Service ", roles[i], " account and exact grant shown in syntax"}, context.temp_allocator)
		testing.expect_value(t, entry.condition, condition)
		if !strings.has_prefix(entry.example, "noko connector google-service ") {
			testing.fail_now(t, "invalid command prefix")
		}
		args := strings.split(entry.example[len("noko connector google-service "):], " ", context.temp_allocator)
		selection, parsed := spec.parse(args)
		testing.expect(t, parsed && selection.grant == suffix && selection.mode == modes[i])
		// Substitute the grant of another real operation.
		if len(args) < 5 {testing.fail_now(t, "missing operation grant")}
		args[4] = "billing.get" if suffix != "billing.get" else "services.enable"
		_, wrong_grant := spec.parse(args)
		testing.expect(t, !wrong_grant)

		storage: [2048]u8
		block, rendered := render_operation(id, storage[:])
		if !rendered || len(block) == 0 {testing.fail_now(t, "missing operation block")}
		testing.expect_value(t, strings.count(string(root), string(block)), 1)
		exact, exact_ok := render_operation(id, storage[:len(block)])
		testing.expect(t, exact_ok && len(exact) == len(block))
		short, short_ok := render_operation(id, storage[:len(block) - 1])
		testing.expect(t, !short_ok && len(short) == 0)
	}
	for key in ([?]string{
		"noko.connector.google-service", "noko.connector.google-service.", "google-service.projects.list",
		"noko.connector.google-service.PROJECTS.LIST", "noko.connector.google-service.projects.list ",
		"noko.connector.google-service.overrides.remove", "noko.connector.home-assistant.projects.list",
	}) {
		entry, found := lookup(key)
		testing.expect(t, !found && entry == {})
		storage: [2048]u8
		out, rendered := render_operation(key, storage[:])
		testing.expect(t, !rendered && len(out) == 0)
	}
}
