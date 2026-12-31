package main

import "core:strconv"
import image "../../../odin/desktopimage"
import q "../../../vendor/raven/quint-odin"

OPERATIONS :: [image.Operation]string {
	.Invalid = "",
	.Init = "init", .Begin = "begin", .Complete = "complete", .Crash = "crash",
	.Lost_Acknowledgement = "lostAcknowledgement", .Cancel = "cancel",
	.Custody_Lost = "custodyLost", .Expired = "expired", .Restart = "restart",
	.Contain = "contain", .Observe = "observe",
}
COMPLETIONS :: [image.Completion]string {
	.None = "none", .Clean = "clean", .Failed = "failed", .Unknown = "unknown",
}
REPLIES :: [image.Reply]string {
	.Invalid = "",
	.Ready = "ready", .Started = "started", .Accepted = "accepted", .Refused = "refused",
	.Observed = "observed", .Recovery = "recovery", .Contained = "contained",
	.Failed = "failed", .Unknown = "unknown",
}
PHASES :: [image.Phase]string {
	.Invalid = "",
	.Idle = "idle", .Active = "active", .Failed = "failed", .Refused = "refused", .Recovery = "recovery", .Received = "received",
}
MOUNTS :: [image.Mount_Status]string {
	.None = "none", .Open = "open", .Checked = "checked", .Detached = "detached", .Unknown = "unknown",
}
DESTINATIONS :: [image.Destination]string {
	.Absent = "absent", .Occupied = "occupied", .Moved = "moved", .Unknown = "unknown",
}
CLEANUP :: [image.Cleanup]string {
	.None = "none", .Pending = "pending", .Contained = "contained",
}
VARS :: [5]string{"input", "op", "reply", "requested", "s"}

fault :: proc(name: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, name, 0}
}

lookup :: proc(o: q.Json_Object, key: string) -> q.Json_Value {
	for member in o {
		if member.key == key do return member.value
	}
	return nil
}

object :: proc(value: q.Json_Value, keys: []string, name: string) -> (q.Json_Object, q.Decode_Error) {
	o, ok := value.(q.Json_Object)
	if !ok || len(o) != len(keys) do return nil, fault(name)
	for key in keys {
		if lookup(o, key) == nil do return nil, fault(key)
	}
	return o, nil
}

natural :: proc(token: string, upper: int) -> (int, bool) {
	if len(token) == 0 || (len(token) > 1 && token[0] == '0') do return 0, false
	for digit in token {
		if digit < '0' || digit > '9' do return 0, false
	}
	n, ok := strconv.parse_int(token, 10)
	return n, ok && 0 <= n && n <= upper
}

bounded :: proc(o: q.Json_Object, name: string, limit: $T) -> (decoded: T, err: q.Decode_Error) {
	wrapped := object(lookup(o, name), {"#bigint"}, name) or_return
	digits, is_text := lookup(wrapped, "#bigint").(string)
	n, ok := natural(digits, int(limit))
	if !is_text || !ok do return {}, fault(name)
	return T(n), nil
}

tag :: proc(o: q.Json_Object, name: string, names: [$T]string) -> (decoded: T, err: q.Decode_Error) {
	value, ok := lookup(o, name).(string)
	if ok && value != "" {
		for spelling, key in names {
			if value == spelling do return key, nil
		}
	}
	return {}, fault(name)
}

flag :: proc(o: q.Json_Object, name: string) -> (bool, q.Decode_Error) {
	value, ok := lookup(o, name).(bool)
	if !ok do return false, fault(name)
	return value, nil
}

decode_input :: proc(value: q.Json_Value) -> (decoded: image.Input, err: q.Decode_Error) {
	o := object(value, {"attempt", "effect", "outcome", "observed", "binding", "explicitKeychain"}, "input") or_return
	r := image.Request{
		attempt = bounded(o, "attempt", image.Attempt.B) or_return,
		effect = bounded(o, "effect", image.Effect.Receipt) or_return,
	}
	return {r, {
		completion = tag(o, "outcome", COMPLETIONS) or_return,
		observed = bounded(o, "observed", image.Evidence.Stapled_Image_B) or_return,
		binding = bounded(o, "binding", image.Evidence.Stapled_Image_B) or_return,
		explicit_keychain = flag(o, "explicitKeychain") or_return,
	}}, nil
}

decode_progress :: proc(value: q.Json_Value) -> (decoded: image.Progress, err: q.Decode_Error) {
	o := object(value, {"count", "last", "stoppedAt", "cut", "custody", "consumed"}, "progress") or_return
	return {
		count = bounded(o, "count", u8(image.Effect.Receipt)) or_return,
		last = bounded(o, "last", image.Effect.Receipt) or_return,
		stopped_at = bounded(o, "stoppedAt", image.Effect.Receipt) or_return,
		cut = bounded(o, "cut", u8(image.Effect.Receipt)) or_return,
		custody = flag(o, "custody") or_return,
		consumed = bounded(o, "consumed", u8(3)) or_return,
	}, nil
}

decode_ticket :: proc(value: q.Json_Value) -> (decoded: image.Ticket, err: q.Decode_Error) {
	o := object(value, {"id", "submitted", "validated"}, "ticket") or_return
	return {
		id = bounded(o, "id", image.Submission_ID.B) or_return,
		submitted = bounded(o, "submitted", image.Evidence.Stapled_Image_B) or_return,
		validated = flag(o, "validated") or_return,
	}, nil
}

decode_content :: proc(value: q.Json_Value) -> (decoded: image.Content, err: q.Decode_Error) {
	o := object(value, {"app", "frozen", "zip", "image", "measured", "checksumRevision", "caskRevision", "manifestAttempt", "manifestRevision"}, "content") or_return
	return {
		app = bounded(o, "app", image.Evidence.Stapled_Image_B) or_return,
		frozen = bounded(o, "frozen", image.Evidence.Stapled_Image_B) or_return,
		zip = bounded(o, "zip", image.Evidence.Stapled_Image_B) or_return,
		image = bounded(o, "image", image.Evidence.Stapled_Image_B) or_return,
		measured = bounded(o, "measured", image.Evidence.Stapled_Image_B) or_return,
		checksum_revision = bounded(o, "checksumRevision", image.Evidence.Stapled_Image_B) or_return,
		cask_revision = bounded(o, "caskRevision", image.Evidence.Stapled_Image_B) or_return,
		manifest_attempt = bounded(o, "manifestAttempt", image.Attempt.B) or_return,
		manifest_revision = bounded(o, "manifestRevision", image.Evidence.Stapled_Image_B) or_return,
	}, nil
}

decode_mount :: proc(value: q.Json_Value) -> (decoded: image.Mount, err: q.Decode_Error) {
	o := object(value, {"status", "observed", "detaches"}, "mounted") or_return
	return {
		status = tag(o, "status", MOUNTS) or_return,
		observed = bounded(o, "observed", image.Evidence.Stapled_Image_B) or_return,
		detaches = bounded(o, "detaches", u8(3)) or_return,
	}, nil
}

decode_publication :: proc(value: q.Json_Value) -> (decoded: image.Publication, err: q.Decode_Error) {
	o := object(value, {"destination", "moves", "approvedAttempt", "approvedDestination", "receiptAttempt"}, "publication") or_return
	return {
		destination = tag(o, "destination", DESTINATIONS) or_return,
		moves = bounded(o, "moves", u8(1)) or_return,
		approved_attempt = bounded(o, "approvedAttempt", image.Attempt.B) or_return,
		approved_destination = bounded(o, "approvedDestination", image.Evidence.Stapled_Image_B) or_return,
		receipt_attempt = bounded(o, "receiptAttempt", image.Attempt.B) or_return,
	}, nil
}

decode_reconciliation :: proc(value: q.Json_Value) -> (decoded: image.Reconciliation, err: q.Decode_Error) {
	o := object(value, {"submission", "id", "drift"}, "reconciliation") or_return
	return {
		submission = bounded(o, "submission", image.Effect.Receipt) or_return,
		id = bounded(o, "id", image.Submission_ID.B) or_return,
		drift = bounded(o, "drift", image.Effect.Receipt) or_return,
	}, nil
}

decode_state :: proc(value: q.Json_Value) -> (decoded: image.State, err: q.Decode_Error) {
	o := object(value, {"phase", "attempt", "progress", "content", "appResult", "dmgResult", "mounted", "publication", "cleanup", "reconciliation", "origStage", "origInstall"}, "s") or_return
	return {
		phase = tag(o, "phase", PHASES) or_return,
		attempt = bounded(o, "attempt", image.Attempt.B) or_return,
		progress = decode_progress(lookup(o, "progress")) or_return,
		content = decode_content(lookup(o, "content")) or_return,
		app_result = decode_ticket(lookup(o, "appResult")) or_return,
		dmg_result = decode_ticket(lookup(o, "dmgResult")) or_return,
		mounted = decode_mount(lookup(o, "mounted")) or_return,
		publication = decode_publication(lookup(o, "publication")) or_return,
		cleanup = tag(o, "cleanup", CLEANUP) or_return,
		reconciliation = decode_reconciliation(lookup(o, "reconciliation")) or_return,
		orig_stage = bounded(o, "origStage", image.Evidence.Stapled_Image_B) or_return,
		orig_install = bounded(o, "origInstall", image.Attempt.B) or_return,
	}, nil
}

decode_row :: proc(value: q.Json_Value, index: int) -> (decoded: image.Row, err: q.Decode_Error) {
	o := object(value, {"#meta", "input", "op", "reply", "requested", "s"}, "row") or_return
	meta := object(lookup(o, "#meta"), {"index"}, "row.#meta") or_return
	token, is_int := lookup(meta, "index").(q.Json_Int)
	row_index, ok := natural(string(token), index)
	if !is_int || !ok || row_index != index do return {}, fault("row.#meta.index")
	return {
		op = tag(o, "op", OPERATIONS) or_return,
		input = decode_input(lookup(o, "input")) or_return,
		s = decode_state(lookup(o, "s")) or_return,
		reply = tag(o, "reply", REPLIES) or_return,
		requested = bounded(o, "requested", image.Effect.Receipt) or_return,
	}, nil
}

decode_trace :: proc(root: q.Json_Value, row_count: int) -> (decoded: q.Json_Array, err: q.Decode_Error) {
	o := object(root, {"#meta", "vars", "states"}, "trace") or_return
	// File metadata may carry nonsemantic provenance in addition to the format
	// and verdict. Per-row metadata has only its exact index.
	meta, meta_ok := lookup(o, "#meta").(q.Json_Object)
	format := lookup(meta, "format").(string) or_else ""
	status := lookup(meta, "status").(string) or_else ""
	if !meta_ok || format != "ITF" || status != "ok" do return nil, fault("trace.#meta")
	vars, vars_ok := lookup(o, "vars").(q.Json_Array)
	if !vars_ok || len(vars) != len(VARS) do return nil, fault("trace.vars")
	for expected, i in VARS {
		name, is_text := vars[i].(string)
		if !is_text || name != expected do return nil, fault("trace.vars")
	}
	rows, rows_ok := lookup(o, "states").(q.Json_Array)
	if !rows_ok || len(rows) == 0 || len(rows) != row_count do return nil, fault("trace.states row count")
	return rows, nil
}
