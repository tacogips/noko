package serviceworkflow_consumer

import "core:strings"
import "core:testing"
import registry "../../../odin/connectors/registry"
import wrike "../../../odin/connectors/wrike/spec"
import resend "../../../odin/connectors/resend/spec"
import ocr "../../../odin/connectors/documentocr/spec"
import operator "../../../odin/operator"

@(test)
service_extension_keeps_exact_ids_examples_and_ordinals :: proc(t: ^testing.T) {
	testing.expect_value(t, operator.count(), 181)
	testing.expect_value(t, operator.service_count(), 36)
	_, past_core := operator.at(181)
	testing.expect(t, !past_core)
	root_bytes: [operator.ROOT_BUF_CAP]u8
	root, rendered := operator.render_root(root_bytes[:])
	testing.expect(t, rendered)

	testing.expect_value(t, registry.validate(), registry.Registry_Error.None)
	Family :: struct {name: string, count, offset: int}
	for expected in ([?]Family{{"wrike", 12, 0}, {"resend", 16, 12}, {"google-document-ocr", 8, 28}}) {
		family := expected.name
		reg, registered := registry.find(family)
		if !registered || len(reg.operations) != expected.count {
			testing.fail_now(t, "missing or duplicated connector registration")
		}
		command, command_err := strings.concatenate({"noko connector ", family, " "}, context.temp_allocator)
		id_prefix, prefix_err := strings.concatenate({"noko.connector.", family, "."}, context.temp_allocator)
		if command_err != nil || prefix_err != nil {testing.fail_now(t, "fixture allocation")}
		for registered_op, i in reg.operations {
			index := expected.offset + i
			entry, ok := operator.service_at(index)
			testing.expect(t, ok && entry.index == 181 + index && entry.op == .Connector &&
				entry.group == .Connector && entry.grant == .Connector_Operation && entry.result == .Json)
			testing.expect(t, entry.grant_text == registered_op.id && strings.has_prefix(entry.id, id_prefix))
			if !strings.has_prefix(entry.id, id_prefix) || !strings.has_prefix(entry.example, command) {
				testing.fail_now(t, "missing qualified ID or command prefix")
			}
			testing.expect_value(t, entry.id[len(id_prefix):], registered_op.id)
			testing.expect(t, strings.has_prefix(entry.syntax, command) && entry.effect_in != "" &&
				entry.condition != "" && entry.limit != "")
			testing.expect(t, .Launches not_in entry.effect && .Reads_Store in entry.effect)
			if registered_op.effect != .Read {
				testing.expect(t, .Writes_Store in entry.effect)
			}
			found, found_ok := operator.service_lookup(entry.id)
			testing.expect(t, found_ok && found == entry)
			_, core_match := operator.lookup(entry.id)
			testing.expect(t, !core_match && !strings.contains(string(root), entry.id))
			for prior_index in 0..<index {
				prior, prior_ok := operator.service_at(prior_index)
				testing.expect(t, prior_ok && prior.id != entry.id)
			}
			example_parses(t, family, entry, entry.example[len(command):], registered_op)

			storage: [4096]u8
			block, fits := operator.render_service(entry.id, storage[:])
			if !fits || len(block) == 0 {testing.fail_now(t, "missing operation help")}
			testing.expect(t, strings.count(string(block), entry.id) == 1 &&
				strings.contains(string(block), entry.syntax) && strings.contains(string(block), entry.example))
			exact, exact_ok := operator.render_service(entry.id, storage[:len(block)])
			testing.expect(t, exact_ok && len(exact) == len(block))
			short, short_ok := operator.render_service(entry.id, storage[:len(block)-1])
			testing.expect(t, !short_ok && len(short) == 0)
		}
	}
}

example_parses :: proc(t: ^testing.T, family: string, e: operator.Entry, tail: string, operation: registry.Operation) {
	args, err := strings.split(tail, " ", context.temp_allocator)
	if err != nil || len(args) < 5 {testing.fail_now(t, "invalid example argv")}
	testing.expect(t, args[0] == e.grant_text && args[3] == "--grant" && args[4] == e.grant_text)
	switch family {
	case "wrike":
		selection, ok := wrike.parse(args)
		testing.expect(t, ok && wrike.operand_options_valid(&selection) &&
			wrike.get(selection.op).name == e.grant_text)
		switch operation.effect {
		case .Read:
			testing.expect(t, selection.mode == .Read && strings.contains(e.condition, "reader"))
		case .Write:
			testing.expect(t, selection.mode == .Plan && strings.contains(e.condition, "writer"))
		case .Delete:
			testing.expect(t, selection.mode == .Plan && strings.contains(e.condition, "admin"))
		case .Send:
			testing.fail_now(t, "unexpected Wrike send")
		}
	case "resend":
		selection, ok := resend.parse(args)
		role := resend.role_name(selection.role)
		testing.expect(t, ok && selection.grant == e.grant_text && role == operation.scope &&
			strings.contains(e.condition, role))
		testing.expect_value(t, .Network in e.effect, selection.role != .Verifier)
		testing.expect_value(t, selection.mode == .Plan, operation.effect != .Read)
	case "google-document-ocr":
		// Only the deletion example quotes one JSON argument with no spaces.
		for &arg in args {arg = strings.trim(arg, "'")}
		selection, ok := ocr.parse(args)
		row := ocr.get(selection.id)
		testing.expect(t, ok && row.operation == e.grant_text && strings.contains(e.condition, ocr.role_text(row.role)))
		testing.expect_value(t, selection.mode == .Read, operation.effect == .Read)
	}
	// A real grant for another row must fail the exact-operation grammar.
	args[4] = "tasks.list" if family == "wrike" else "domains.list" if family == "resend" else ocr.OPERATION_GET
	if args[4] == e.grant_text {
		args[4] = "tasks.get" if family == "wrike" else "domains.get" if family == "resend" else ocr.P + "list"
	}
	switch family {
	case "wrike":
		_, ok := wrike.parse(args)
		testing.expect(t, !ok)
	case "resend":
		_, ok := resend.parse(args)
		testing.expect(t, !ok)
	case "google-document-ocr":
		_, ok := ocr.parse(args)
		testing.expect(t, !ok)
	}
}

@(test)
service_extension_rejects_aliases_and_core_ids :: proc(t: ^testing.T) {
	for i in ([?]int{-1, 36, 181, max(int)}) {
		out, ok := operator.service_at(i)
		testing.expect(t, !ok && out == {})
	}
	for id in ([?]string{
		"", "noko.connector.wrike", "noko.connector.wrike.query", "noko.connector.wrike.auth.login",
		"noko.connector.wrike.Tasks.List", "noko.connector.wrike.tasks.list ", "wrike.tasks.list",
		"noko.connector.resend.emails send", "noko.connector.resend.auth.login",
		"noko.connector.google-document-ocr.discovery",
		"noko.connector.google-document-ocr.documentai.projects.locations.processors.list",
		"noko.connector.google-document-ocr.projects.locations.processors.get",
		"noko.connector.gcs.objects.get", "noko.connector.google-service.projects.list",
		"noko.workflow.catalog.show",
	}) {
		entry, found := operator.service_lookup(id)
		testing.expect(t, !found && entry == {})
		storage: [256]u8
		out, rendered := operator.render_service(id, storage[:])
		testing.expect(t, !rendered && len(out) == 0)
	}
}
