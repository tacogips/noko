package resend_writer

import "core:encoding/json"
import "core:mem"
import "../account"
import "../model"
import "../spec"
import "../storage"

Message :: struct #packed {
	length: u16,
	id: [512]u8,
}

Result :: struct {
	state: State,
	messages: [100]Message,
	count: int,
	output: []u8,
}

result_destroy :: proc(result: ^Result) {
	if len(result.output) != 0 {mem.zero_explicit(raw_data(result.output), len(result.output))}
	delete(result.output)
	result^ = {}
}

message_id :: proc(message: ^Message) -> string {
	if int(message.length) > len(message.id) {return ""}
	return string(message.id[:message.length])
}

@(private)
Receipt :: struct #packed {
	plan: Digest,
	version: u8,
	state: State,
	count: u8,
	messages: [100]Message,
	authentication: Digest,
}

@(private)
receipt_bytes :: proc(r: ^Receipt) -> []u8 {
	return (cast(^[size_of(Receipt)]u8)r)[:]
}

@(private)
receipt_tag :: proc(r: ^Receipt, key: ^storage.Key) -> Digest {
	return storage.tag(key, "resend/receipt/v1", receipt_bytes(r)[:offset_of(Receipt, authentication)])
}

@(private)
save_receipt :: proc(records: Records, key: ^storage.Key, plan: ^Plan, result: ^Result) -> bool {
	receipt := Receipt{
		plan = plan.tag, version = spec.VERSION, state = result.state, count = u8(result.count),
		messages = result.messages,
	}
	receipt.authentication = receipt_tag(&receipt, key)
	name: [96]u8
	if storage.write_once(records.dir, storage.leaf(&name, "receipt-", plan.intent[:]), receipt_bytes(&receipt)) != .Durable {
		return false
	}
	for &known in result.messages[:result.count] {
		id := message_id(&known)
		if id != "" && !storage.remember_message(records.dir, key, plan.scope, id) {return false}
	}
	return true
}

status :: proc(records: Records, session: ^account.Session, args: ^spec.Selection) -> Result {
	if !spec.operation_valid(args) || args.mode != .Status || !records_ok(records, session) {return {}}
	key: storage.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan, valid := load_plan(records, session, args, &key)
	if !valid {return {}}
	name: [96]u8
	marker, consumed := storage.read_record(records.dir, storage.leaf(&name, "claim-", plan.intent[:]), size_of(Claim))
	defer storage.file_destroy(&marker)
	if consumed == .Absent && records_ok(records, session) {return {state = .Planned}}
	if consumed != .Durable || !claim_valid(&key, &plan, marker.bytes) {return {state = .Outcome_Unknown}}
	file, st := storage.read_record(records.dir, storage.leaf(&name, "receipt-", plan.intent[:]), size_of(Receipt))
	defer storage.file_destroy(&file)
	if st != .Durable || len(file.bytes) != size_of(Receipt) {return {state = .Outcome_Unknown}}
	receipt: Receipt
	copy(receipt_bytes(&receipt), file.bytes)
	computed := receipt_tag(&receipt, &key)
	if receipt.plan != plan.tag || !storage.equal(&computed, &receipt.authentication) ||
				receipt.version != spec.VERSION || int(receipt.count) > len(receipt.messages) ||
				receipt.state < .Outcome_Unknown || receipt.state > .Confirmed || !records_ok(records, session) {
		return {state = .Outcome_Unknown}
	}
	return {state = receipt.state, count = int(receipt.count), messages = receipt.messages}
}

@(private)
answer :: proc(response: []u8, status_code: int, credential: string, args: ^spec.Selection, count: int) -> Result {
	result := Result{state = .Outcome_Unknown}
	if status_code == 401 || status_code == 403 {result.state = .Auth_Rejected; return result}
	switch status_code {
	case 400, 404, 409, 413, 415, 422, 429:
		result.state = .Rejected
		return result
	}
	if status_code < 200 || status_code >= 300 || status_code == 206 {return result}
	doc: model.Document
	defer model.close(&doc)
	value, valid := model.open(&doc, string(response), spec.MAX_BODY)
	obj, object := value.(json.Object)
	if !valid || !object {return result}
	result.count = count
	complete := true
	if args.id == .Emails_Batch {
		entries, array := obj["data"].(json.Array)
		if !array || len(entries) > count {return result}
		complete = len(entries) == count
		if errors, present := obj["errors"]; present {
			details, error_array := errors.(json.Array)
			if !error_array || len(details) > 0 {complete = false}
		}
		for entry, index in entries {
			item, entry_object := entry.(json.Object)
			if !entry_object || !read_message(&result.messages[index], item, credential) {complete = false}
		}
		repeated: [100]bool
		for i in 0..<count {
			if result.messages[i].length == 0 {continue}
			for j in 0..<i {
				if result.messages[i] == result.messages[j] {
					repeated[i], repeated[j], complete = true, true, false
				}
			}
		}
		for repeat, i in repeated {
			if repeat {result.messages[i] = {}}
		}
	} else {
		complete = read_message(&result.messages[0], obj, credential)
		if args.id == .Emails_Update && message_id(&result.messages[0]) != args.target {
			result.messages[0], complete = {}, false
		}
	}
	if !complete {return result}
	result.state = .Accepted_Pending if status_code == 202 else .Confirmed
	if model.sanitize(&value, credential) {
		output, ok := model.marshal_safe(value, credential, spec.MAX_BODY)
		if ok {result.output = output}
	}
	return result
}

@(private)
read_message :: proc(message: ^Message, value: json.Object, credential: string) -> bool {
	id := model.text(value, "id")
	if _, denied := value["error"]; denied {return false}
	if !spec.identifier(id) || !model.safe_string(id, credential) {return false}
	message.length = u16(copy(message.id[:], id))
	return true
}
