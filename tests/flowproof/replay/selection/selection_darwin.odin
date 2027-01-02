package selection

import "core:crypto/sha2"
import "core:fmt"
import "core:reflect"
import fp "../../../../odin/flowplan"
import ph "../../../../odin/planhost"
import rh "../../../../odin/runhost"
import wrike "../../../../odin/connectors/wrike/spec"
import resend "../../../../odin/connectors/resend/spec"
import ocr "../../../../odin/connectors/documentocr/spec"
import gmail "../../../../odin/connectors/gmail/spec"
import google "../../../../odin/connectors/googleservice/spec"

@(private)
WRIKE :: "wrike.tasks.create"
@(private)
WRIKE_UPDATE :: "wrike.tasks.update"
@(private)
BATCH :: "resend.emails.batch"
@(private)
UPDATE :: "resend.emails.update"
@(private)
OCR :: "google-document-ocr.processors.batchProcess"
@(private)
OCR_QUALIFIED :: "google-document-ocr.projects.locations.processors.batchProcess"
@(private)
DRAFT :: "gmail.draft_create"
@(private)
SEND :: "gmail.send_message"
@(private)
COLLECT :: "gmail.collect"
@(private)
RESUME :: "gmail.resume"
@(private)
PROJECTS :: "google-service.projects.list"
@(private)
APPROVAL :: "0123456789abcdef0123456789abcdef"
@(private)
CONFIRM :: APPROVAL + APPROVAL
@(private)
CHANGED :: "1123456789abcdef0123456789abcdef" + APPROVAL
@(private)
REVIEWED_BYTES :: `{"fixture":"reviewed"}`
@(private)
REVIEWED_DIGEST :: "30dfdf05b19019cf1300143cf8ea61a42c4d3d57d0c2d2b8409f558967d3abf9"
@(private)
INPUT_PATH :: "/private/flowproof/input.json"
@(private)
OTHER_PATH :: "/private/flowproof/other.json"
@(private)
AUTHORITY :: "01010101010101010101010101010101"

@(private)
native_rows := [?]string{WRIKE, BATCH, UPDATE, OCR, DRAFT, SEND, COLLECT, RESUME, PROJECTS}

@(private)
Driver :: struct {
	state: State,
	plan: fp.Plan,
	source: [2048]byte,
	operation: [128]byte,
	tag: [48]byte,
	grant_text: [2048]byte,
	coordinate: [rh.CATALOG_TOKEN_MAX]byte,
	parse_kind: [32]byte,
	size: int,
	op: fp.Native_Op,
	view: fp.Native_View,
	pinned: rh.Native_Connector_Preview,
}

@(private)
saved_source :: proc(row: string, digest: string, buf: []byte) -> []byte {
	native: string
	switch row {
	case WRIKE:
		native = `{"op":"wrike.tasks.create","account":"saved","version":1,"operands":{"folderId":"F","title":"fixture","correlation":"fixture","readerAccount":"reader","readerGrant":"tasks.list"}}`
	case BATCH, UPDATE:
		b: [512]byte
		target := `,"id":"mail"` if row == UPDATE else ""
		native = fmt.bprintf(b[:], `{{"op":"%s","account":"saved","version":1,"input":"%s","inputSha256":"%s"%s}}`, row, INPUT_PATH, digest, target)
		return plan_source(native, buf)
	case OCR:
		native = `{"op":"` + OCR_QUALIFIED + `","account":"saved","version":"v1","project":"demo","location":"us","processor":"scanner","allowPaid":true,"gcsInput":"gs://input-bucket/report.pdf","gcsOutput":"gs://output-bucket/result/","inputGeneration":"19","storageAccount":"storage","readerAccount":"reader"}`
	case DRAFT, SEND:
		b: [512]byte
		if row == DRAFT {
			native = fmt.bprintf(b[:], `{{"op":"%s","account":"saved","mailSha256":"%s"}}`, row, digest)
		} else {
			native = fmt.bprintf(b[:], `{{"op":"%s","account":"saved","version":1,"operands":{{"mailSha256":"%s"}}}}`, row, digest)
		}
		return plan_source(native, buf)
	case COLLECT, RESUME:
		b: [512]byte
		native = fmt.bprintf(b[:], `{{"op":"%s","account":"saved","q":"in:inbox","first":2}}`, row)
		return plan_source(native, buf)
	case PROJECTS:
		native = `{"op":"google-service.projects.list","account":"saved"}`
	case:
		return nil
	}
	return plan_source(native, buf)
}

@(private)
plan_source :: proc(native: string, buf: []byte) -> []byte {
	return transmute([]byte)fmt.bprintf(buf, `{{"format":"noko-plan-2","id":"saved","entryStepId":"start","nodes":[{{"id":"seed","kind":"literal","text":"go"}},{{"id":"provider","kind":"native","native":%s}}],"steps":[{{"id":"start","nodeId":"seed"}},{{"id":"native","nodeId":"provider"}}],"transitions":[{{"fromStepId":"start","target":{{"kind":"local","toStepId":"native"}}}}]}}`, native)
}

@(private)
is_saved :: proc(row: string) -> bool {
	for allowed in native_rows {if row == allowed {return true}}
	return false
}

@(private)
is_service :: proc(row: string) -> bool {
	return row == WRIKE || row == BATCH || row == UPDATE || row == OCR || row == SEND
}

@(private)
is_mutation :: proc(row: string) -> bool {return is_service(row) || row == WRIKE_UPDATE || row == DRAFT}

@(private)
qualified :: proc(family, name: string, buf: []byte) -> string {
	return fmt.bprintf(buf, "%s.%s", family, name)
}

@(private)
view_row :: proc(view: fp.Native_View, buf: []byte) -> (arm, operation, account: string) {
	#partial switch v in view {
	case fp.Wrike_View: return "Wrike_View", qualified("wrike", wrike.get(v.operation).name, buf), v.account
	case fp.Resend_View: return "Resend_View", qualified("resend", resend.get(v.operation).name, buf), v.account
	case fp.DocumentOCR_View:
		if ocr.get(v.selection.id).operation == "projects.locations.processors.batchProcess" {
			return "DocumentOCR_View", OCR, v.selection.account
		}
		return "DocumentOCR_View", qualified("google-document-ocr", ocr.get(v.selection.id).operation, buf), v.selection.account
	case fp.Gmail_View: return "Gmail_View", fp.native_op_name(v.operation), v.account
	case fp.Gmail_Action_View: return "Gmail_Action_View", qualified("gmail", gmail.get(v.operation).name, buf), v.account
	case fp.Google_Service_View: return "Google_Service_View", qualified("google-service", google.get(v.operation).suffix, buf), v.account
	case: if view == nil {return "None", "", ""}
	}
	return "unrecognized", "", ""
}

@(private)
select_saved :: proc(c: Trace_Context, d: ^Driver, input: Input) -> bool {
	d.op, d.view, d.pinned = .Invalid, nil, {}
	d.state.lowered, d.state.preview = {}, {}
	fp.release(&d.plan)
	source := saved_source(input.saved, REVIEWED_DIGEST, d.source[:])
	d.size = len(source)
	diagnostic: fp.Diagnostic
	d.plan, diagnostic = ph.open_inputs(source, {}, ph.stored_native_caps(), c.a)
	if diagnostic.code != .None {return failure(c, "lowered", "cannot compile %s: %v", input.saved, diagnostic)}
	sum, summary_ok := fp.summary(&d.plan)
	if !summary_ok || sum.natives != 1 || sum.steps != 2 || sum.revision != source_hash(source) || sum.instance == {} {
		return failure(c, "lowered", "unexpected plan summary %v", sum)
	}
	index: fp.Step_Index = 0 if input.location == "literal" else 1
	step, found := fp.step(&d.plan, index)
	if !found || step.role != .Ordinary {return failure(c, "lowered", "missing ordinary step %d", index)}
	d.op, d.view, _ = fp.native(&d.plan, step.node)
	// The projection borrows the driver and plan until the next selection.
	arm, name, account := view_row(d.view, d.operation[:])
	d.state.lowered = {fmt.bprintf(d.tag[:], "%v", d.op), arm, name, account}
	if d.op == .Invalid {d.state.lowered.tag = "Invalid"}

	coord, parsed := rh.catalog_token_parse(fmt.bprintf(d.coordinate[:], "%s/%s/%d", AUTHORITY, input.coordinate, input.sequence))
	if !parsed || coord.id != input.coordinate || coord.sequence != i64(input.sequence) {
		return failure(c, "inp.coordinate", "invalid concrete catalog token")
	}
	service, sop, sv, has_service := rh.native_service_preview(&d.plan, coord, index)
	mail, mv, has_mail := rh.native_gmail_preview(&d.plan, coord, index)
	project, has_google := rh.native_connector_preview(&d.plan, coord, index)
	if has_service && (sop != d.op || !service_view_equal(d.view, sv)) {return failure(c, "preview.service", "wrong typed view")}
	if has_mail && !mail_equal(d.view, mv) {return failure(c, "preview.gmail", "wrong typed view")}
	d.state.preview = {service = has_service, gmail = has_mail, google = has_google}
	presence := [3]bool{has_service, has_mail, has_google}
	for p, i in ([3]rh.Native_Connector_Preview{service, mail, project}) {
		if presence[i] != (p != {}) {return failure(c, "preview", "inconsistent preview presence")}
		if !presence[i] {continue}
		if d.pinned != {} || p.snapshot != coord || p.step != step.id || p.source != sum.revision || p.instance != sum.instance {
			return failure(c, "preview", "unexpected concrete preview %v", p)
		}
		d.pinned = p
		d.state.preview.stepId, d.state.preview.source, d.state.preview.instance, d.state.preview.sequence =
			p.step, "saved-revision", "compiled-instance", int(p.snapshot.sequence)
	}
	return true
}

@(private)
service_view_equal :: proc(want, got: fp.Native_View) -> bool {
	#partial switch view in want {
	case fp.Wrike_View: return typed_view_equal(view, got)
	case fp.Resend_View: return typed_view_equal(view, got)
	case fp.DocumentOCR_View: return typed_view_equal(view, got)
	case fp.Gmail_Action_View: return typed_view_equal(view, got)
	}
	return false
}

@(private)
typed_view_equal :: proc(want: $T, got: fp.Native_View) -> bool {
	view, ok := got.(T)
	return ok && view == want
}

@(private)
mail_equal :: proc(view: fp.Native_View, mail: fp.Gmail_View) -> bool {
	v, ok := view.(fp.Gmail_View)
	return ok && v == mail
}

@(private)
empty_observation :: proc() -> Observation {return {grant = {arm = "None"}}}

@(private)
apply :: proc(c: Trace_Context, d: ^Driver, input: Input, gaps: ^Host_Gaps = nil) -> bool {
	prior := d.state
	d.state.inp = input
	d.state.observed = empty_observation()
	d.state.draftBeforeSend, d.state.previousExact = false, false
	if c.step == 0 {
		d.state.inp = {op = "init"}
		d.state.lowered = {tag = "Invalid", arm = "None"}
		if input != d.state.inp {return failure(c, "inp", "invalid initial action %v", input)}
		return true
	}
	switch input.op {
	case "select":
		if !is_saved(input.saved) || input.selector != "" || input.variant != "" ||
		   !(input.location == "literal" && input.coordinate == "saved" && input.sequence == 1 ||
		     input.location == "native" && (input.coordinate == "saved" && (input.sequence == 1 || input.sequence == 2) ||
		                                    input.coordinate == "foreign" && input.sequence == 1)) {
			return failure(c, "inp", "invalid selection %v", input)
		}
		if !select_saved(c, d, input) {return false}
		d.state.saved = input.saved
		d.state.draftBeforeSend = prior.inp.op == "select" && prior.preview.gmail && prior.saved == DRAFT &&
			d.state.preview.service && d.state.saved == SEND && prior.preview.sequence == d.state.preview.sequence
	case "status":
		if prior.saved == "" || input != (Input{op = "status", saved = prior.saved}) {
			return failure(c, "inp", "invalid status %v", input)
		}
	case "selector", "guard", "host":
		if input.saved != prior.saved || input.location != "" || input.coordinate != "" ||
		   prior.preview.sequence == 0 || input.sequence != prior.preview.sequence {
			return failure(c, "inp", "probe does not name the selected coordinates: %v", input)
		}
		switch input.op {
		case "selector": if !selector_probe(c, d, input) {return false}
		case "guard": if !guard_probe(c, d, input) {return false}
		case "host": if !host_probe(c, d, input, gaps) {return false}
		}
		d.state.draftBeforeSend = prior.draftBeforeSend && prior.inp.op == "select" &&
			input.op == "selector" && input.saved == SEND && input.selector == DRAFT && input.variant == "exact"
		consecutive := prior.inp.saved == input.saved && prior.inp.op == input.op && prior.inp.variant == "exact"
		d.state.previousExact = consecutive && (
			input.op == "selector" && prior.inp.selector == input.selector && prior.observed.structural == "Matched" &&
			(input.saved == UPDATE && input.variant == "wrong_reader_right" || input.saved == OCR && input.variant == "duplicate_storage") ||
			input.op == "guard" && prior.observed.guardResult == "Accepted" && input.variant == "nonzero_item")
	case:
		return failure(c, "inp.op", "unexpected action %q", input.op)
	}
	return true
}

@(private)
apply_paired :: proc(c: Trace_Context, d: ^Driver, input: Input, actual: State) -> bool {
	gaps: Host_Gaps
	if !apply(c, d, input, &gaps) {return false}
	out := &d.state.observed
	private_obs := actual.observed

	// Compare all overlap before supplying any private-only field. Start
	// from private actual and mask only the fields this public action cannot
	// measure, using the initialized public values for those positions.
	overlap := actual
	if gaps == .Preparation {
		overlap.observed.binding = out.binding
		overlap.observed.preparation = out.preparation
		overlap.observed.workerEntries = out.workerEntries
	}
	if gaps != .None {
		overlap.observed.remainingMs = out.remainingMs
		overlap.observed.budgetMs = out.budgetMs
		overlap.observed.anchoredBeforeSample = out.anchoredBeforeSample
	}
	if d.state != overlap && !compare_actual(c, "", d.state, overlap) {return false}

	if gaps == .Preparation {
		if private_obs.workerEntries != 0 {
			return failure(c, "observed.workerEntries", "private refusal entered %d workers", private_obs.workerEntries)
		}
		out.binding = private_obs.binding
		out.preparation = private_obs.preparation
		out.workerEntries = private_obs.workerEntries
	}
	if gaps != .None {
		out.remainingMs = private_obs.remainingMs
		out.budgetMs = private_obs.budgetMs
		out.anchoredBeforeSample = private_obs.anchoredBeforeSample
	}
	return d.state == actual || compare_actual(c, "", d.state, actual)
}

// Both sides are typed and have the same schema. Recurse in declaration
// order to identify the first field where public and private actual disagree.
@(private)
compare_actual :: proc(c: Trace_Context, path: string, public, private_actual: any) -> bool {
	switch left in public {
	case string:
		if left == private_actual.(string) {return true}
	case bool:
		if left == private_actual.(bool) {return true}
	case int:
		if left == private_actual.(int) {return true}
	case:
		for i in 0..<reflect.struct_field_count(public.id) {
			field := reflect.struct_field_at(public.id, i)
			buf: [256]byte
			name := field.name if path == "" else fmt.bprintf(buf[:], "%s.%s", path, field.name)
			if !compare_actual(c, name, reflect.struct_field_value(public, field),
				reflect.struct_field_value(private_actual, field)) {return false}
		}
		return true
	}
	return failure(c, path, "public observed %v, private observed %v", public, private_actual)
}

@(private)
source_hash :: proc(source: []byte) -> [32]byte {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, source)
	digest: [32]byte
	sha2.final(&h, digest[:])
	return digest
}
