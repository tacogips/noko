package main

import anydoc "../../anydoc"
import catalog "../../connectors/catalog"
import cliargs "../../cliargs"
import document "../../documentcli"
import flowrun "../../flowrun"
import operator "../../operator"
import pdfcli "../../pdfcli"
import sapi "../../serviceapi"
import sm "../../servicemanifest"
import "core:strings"

SERVICE_EFFECTS_USAGE :: "usage: noko service effects --profile inspect|reader [--scope discover|read ...] [--id ID]\n"
SERVICE_EFFECTS_HELP :: SERVICE_EFFECTS_USAGE +
	"Compare shipped connector effects. inspect shows public Web descriptions and deferred families.\n" +
	"reader also shows private local reads and their activation conditions. Scopes only narrow visibility.\n" +
	"The comparison grants no execution, file access, network, mutation or model input rights.\n"

SERVICE_EFFECTS_PLATFORM :: catalog.Platform.Darwin when ODIN_OS == .Darwin else
	(catalog.Platform.Windows when ODIN_OS == .Windows else catalog.Platform.Linux)

@(private)
Service_Effects_Options :: struct {
	profile: string,
	ceiling: sm.Scopes,
	request: sm.Request,
}

@(private)
service_effects_parse :: proc(tail: []string) -> (Service_Effects_Options, bool) {
	profile, id := "", ""
	names: [SERVICE_SCOPE_ARGS_MAX]string
	n := 0
	if len(tail) % 2 != 0 {return {}, false}
	for i := 0; i < len(tail); i += 2 {
		value := tail[i+1]
		if value == "" || strings.has_prefix(value, "--") {return {}, false}
		switch tail[i] {
		case "--profile":
			if profile != "" {return {}, false}
			profile = value
		case "--id":
			if id != "" || len(value) > sm.EFFECT_ID_BYTES {return {}, false}
			id = value
		case "--scope":
			if n >= len(names) {return {}, false}
			names[n] = value
			n += 1
		case: return {}, false
		}
	}
	ceiling, ok := sm.profile_ceiling(profile)
	if !ok {return {}, false}
	req, err := sm.request_from_names(names[:n], id, false)
	if err != .None {return {}, false}
	return {profile, ceiling, req}, true
}

service_effects_main :: proc(tail: []string) -> int {
	flowrun.native_ignore_sigpipe()
	if len(tail) == 1 && (tail[0] == "--help" || tail[0] == "-h") {
		return help_write(SERVICE_EFFECTS_HELP)
	}
	opts, ok := service_effects_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, SERVICE_EFFECTS_USAGE)
		return 2
	}
	storage: Service_Effects_Storage
	snapshot, err := service_effects_build(&storage, SERVICE_EFFECTS_PLATFORM)
	if err != .None {return service_refuse("effect_catalog")}
	selected, denied := sm.effects_select(&snapshot, opts.ceiling, opts.request)
	if denied != .None {return service_refuse(service_error_name(denied))}
	output, alloc := make([]u8, sapi.RESPONSE_BYTES)
	if alloc != nil {return service_refuse("internal")}
	defer delete(output)
	line, rendered := sapi.render_effects_json(output, &snapshot, selected, opts.profile)
	if rendered != .None {return service_refuse("effect_output")}
	return help_write(line)
}

// The snapshot borrows this caller-owned storage. Build all families through
// one checked append path and validate their combined IDs before publishing.
Service_Effects_Storage :: struct {
	rows: [sm.MAX_OPERATIONS]sm.Effect_Row,
	local_ops: [catalog.ROUTES][2]sm.Effect_Operation,
	web_ops: [WEB_EFFECT_OPERATION_COUNT]sm.Effect_Operation,
}

service_effects_build :: proc(storage: ^Service_Effects_Storage, platform: catalog.Platform) -> (sm.Effects, sm.Error) {
	n := 0
	if !service_effects_local(storage, &n) || !service_effects_web(storage, &n) ||
	   !service_effects_add(storage, &n, {id = "marketing", family = "marketing", version = 1, deferred = true}) {
		return {}, .Bad_Input
	}
	return sm.effects_compile(storage.rows[:n], platform)
}

@(private)
service_effects_add :: proc(storage: ^Service_Effects_Storage, n: ^int, row: sm.Effect_Row) -> bool {
	if n^ >= len(storage.rows) {return false}
	storage.rows[n^] = row
	n^ += 1
	return true
}

@(private, rodata)
PRIVATE_DIRECTORY_GRANT := [1]string{"Read_Private_Directory"}

@(private)
document_effect_limits :: proc(d: catalog.Descriptor) -> sm.Effect_Limits {
	l: sm.Effect_Limits
	dl, cl := d.default_limits, d.ceiling_limits
	sm.effect_limit_set(&l, .Files_Min, 1)
	sm.effect_limit_set(&l, .Files_Max, u32(dl.documents))
	sm.effect_limit_set(&l, .Catalog_Files_Max, u32(cl.documents))
	sm.effect_limit_set(&l, .Leaf_Bytes, anydoc.MAX_NAME_BYTES)
	sm.effect_limit_set(&l, .Directory_Bytes, document.MAX_ROOT_BYTES)
	sm.effect_limit_set(&l, .Input_Default_Bytes, u32(dl.input_bytes))
	sm.effect_limit_set(&l, .Input_Bytes, u32(cl.input_bytes))
	sm.effect_limit_set(&l, .Markdown_Default_Bytes, u32(dl.markdown_bytes))
	sm.effect_limit_set(&l, .Markdown_Bytes, u32(cl.markdown_bytes))
	sm.effect_limit_set(&l, .Batch_Input_Default_Bytes, u32(dl.batch_input_bytes))
	sm.effect_limit_set(&l, .Batch_Input_Bytes, u32(cl.batch_input_bytes))
	sm.effect_limit_set(&l, .Batch_Output_Default_Bytes, u32(dl.batch_output_bytes))
	sm.effect_limit_set(&l, .Batch_Output_Bytes, u32(cl.batch_output_bytes))
	sm.effect_limit_set(&l, .Work_Default, u32(dl.work))
	sm.effect_limit_set(&l, .Work_Max, u32(cl.work))
	sm.effect_limit_set(&l, .Reads_Default, u32(dl.reads))
	sm.effect_limit_set(&l, .Reads_Max, u32(cl.reads))
	return l
}

@(private)
service_effects_local :: proc(storage: ^Service_Effects_Storage, n: ^int) -> bool {
	reg := catalog.registration_table()
	if catalog.registration_validate(reg[:]) != .None || catalog.count() + 1 != len(storage.local_ops) {return false}
	for &ops, i in storage.local_ops {
		d, is_document := catalog.at(i)
		id := d.id if is_document else catalog.ID_PDF_INFO
		entry, found := operator.lookup(id)
		if !found {return false}
		latest := catalog.registration_latest(id)
		r, current_ok := catalog.registration_lookup(id, latest)
		first, first_ok := catalog.registration_lookup(id, 1)
		if !current_ok || !first_ok || r.scopes != {.Read_Private_Directory} || r.effect != {.Reads_Local} {return false}
		input, output := "", ""
		switch r.route {
		case .Document_Detect:
			if !is_document || d.request != .Detect_Request || d.result != .Classification {return false}
			input, output = "Detect_Request", "Classification"
		case .Document_Convert:
			if !is_document || d.request != .Convert_Request || d.result != .Markdown {return false}
			input, output = "Convert_Request", "Markdown"
		case .Pdf_Info:
			if is_document {return false}
			input, output = "Info_Request", "Pdf_Info"
		case .None: return false
		}
		ops[0] = {
			id = "direct", cli = entry.syntax, input = input, output = output,
			effect = .Read_Private, grants = PRIVATE_DIRECTORY_GRANT[:], persistence = "none",
			platforms = r.platforms,
			requirements = "--authorize-read and an absolute private directory with 1 to 10 distinct leaves",
		}
		if is_document {
			parsed: document.Parsed
			ops[0].linked = false
			if document.parse({d.verb, "--authorize-read", "--directory", "/example", "--file", "example.txt"}, &parsed) &&
			   parsed.authorize && parsed.descriptor.id == d.id && document.root_ok(parsed.directory) {
				names: [1]string
				direct := catalog.resolve(d.id, d.version, d.request, d.result, parsed.args[:parsed.n],
					{platform = .Darwin, granted = d.scopes}, names[:])
				ops[0].linked = direct.refusal == .None && direct.plan.op == d.op
			}
			ops[0].limits = document_effect_limits(d)
		} else {
			items: [pdfcli.PDF_ITEMS]cliargs.Item
			parsed := pdfcli.decide({"info", "example.pdf"}, items[:])
			ops[0].linked = parsed.kind == .Run && parsed.request.command == .Info
			ops[0].input = "Pdf_Path"
			ops[0].grants = nil
			ops[0].requirements = "explicit local PDF path"
			sm.effect_limit_set(&ops[0].limits, .Input_Bytes, pdfcli.MAX_INPUT_BYTES)
		}
		ops[1] = {
			id = "activated", cli = "noko connector resolve|invoke --store ABS --store-id HEX --operation ID --generation G --pin HEX --directory ABS --file LEAF [--max-input-bytes N] [--max-output-bytes N]",
			input = input, output = output, effect = .Read_Private, grants = PRIVATE_DIRECTORY_GRANT[:],
			persistence = "reads private connector state",
			requirements = "separate connector activate --authorize-read for the store ID, release pin, generation, absolute private directory, one file digest, byte caps and expiry",
			platforms = r.platforms, linked = service_effects_local_handler(r.handler), condition = .Activation_Required,
		}
		l := &ops[1].limits
		sm.effect_limit_set(l, .Files_Min, 1)
		sm.effect_limit_set(l, .Files_Max, 1)
		sm.effect_limit_set(l, .Leaf_Bytes, anydoc.MAX_NAME_BYTES)
		sm.effect_limit_set(l, .Directory_Bytes, document.MAX_ROOT_BYTES)
		sm.effect_limit_set(l, .Release, latest)
		sm.effect_limit_set(l, .Input_Release_1_Bytes, u32(first.input_ceiling))
		sm.effect_limit_set(l, .Input_Release_2_Bytes, u32(r.input_ceiling))
		sm.effect_limit_set(l, .Output_Bytes, u32(r.output_ceiling))
		sm.effect_limit_set(l, .Encoded_Bytes, u32(catalog.ENCODED_OUTPUT_BYTES))
		if !service_effects_add(storage, n, {id = id, family = "document" if is_document else "pdf",
			version = d.version if is_document else r.schema, private_read = true, operations = ops[:]}) {return false}
	}
	return true
}
