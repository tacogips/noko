package googlemarketing

import "core:strings"
import effects "../soceffects"
import spec "spec"

Mode :: enum u8 {Invalid, Read, Validate, Offline_Plan, Preview, Apply, Status, Saved_Preview}

Rights :: spec.Rights

Assertions :: struct {
	customer_id, resource_name, manager_customer_id, client_customer_id: string,
}

Command :: struct {
	id: spec.ID,
	mode: Mode,
	operands: spec.Operands,
	account: string,
	rights: Rights,
	assertions: Assertions,
	approval: effects.Approval,
	intent: effects.Intent_ID,
	snapshot, step: string,
}

LOOKUP_GRANT :: spec.LOOKUP_GRANT

assertions_for :: proc(operands: spec.Operands) -> Assertions {
	values := spec.unpack(operands)
	return {values[.Customer_Id], values[.Resource_Name], values[.Manager_Customer_Id], values[.Client_Customer_Id]}
}

rights_valid :: proc(row: spec.Row, account: string, rights: Rights, mode: Mode) -> bool {
	if mode == .Offline_Plan || mode == .Status {return spec.account_valid(account) && rights == {}}
	return spec.rights_valid(row, account, rights)
}

valid :: proc(cmd: Command) -> bool {
	row := spec.get(cmd.id)
	if !rights_valid(row, cmd.account, cmd.rights, cmd.mode) {return false}
	if cmd.mode != .Apply && (cmd.approval != {} || cmd.assertions != {}) {return false}
	if cmd.mode != .Status && cmd.intent != {} {return false}
	if cmd.mode != .Saved_Preview && (cmd.snapshot != "" || cmd.step != "") {return false}
	if cmd.mode == .Status {return spec.effects(row) && cmd.intent != {} && cmd.operands == nil}
	if cmd.mode == .Saved_Preview {return spec.saved(row) && cmd.operands == nil && cmd.snapshot != "" && cmd.step != ""}
	if spec.validate(cmd.id, cmd.operands) != .Valid {return false}
	switch cmd.mode {
	case .Read: return row.effect == .Read
	case .Validate: return row.effect == .Validate
	case .Offline_Plan: return spec.effects(row) || row.effect == .Local_Plan
	case .Preview: return spec.effects(row)
	case .Apply:
		return spec.effects(row) && cmd.assertions == assertions_for(cmd.operands) &&
			cmd.approval.id != {} && cmd.approval.confirm != {} &&
			(cmd.approval.issued == 0 && cmd.approval.expires == 0 ||
				cmd.approval.issued > 0 && cmd.approval.issued <= max(i64) - effects.APPROVAL_SECONDS &&
				cmd.approval.expires == cmd.approval.issued + effects.APPROVAL_SECONDS)
	case .Status, .Saved_Preview, .Invalid: return false
	}
	return false
}

parse :: proc(args: []string) -> (Command, bool) {
	if len(args) < 1 || len(args) > 40 {return {}, false}
	cmd := Command{id = spec.resolve(args[0])}
	row := spec.get(cmd.id)
	if row.id == .Invalid {return {}, false}
	fields: spec.Fields
	seen: [40]string
	seen_count := 0
	related, related_ops: [3]string
	related_count := 0
	grant, reader_grant, apply, confirm: string
	for index := 1; index < len(args); {
		flag := args[index]
		index += 1
		if flag != "--related-grant" {
			for before in seen[:seen_count] {
				if before == flag {return {}, false}
			}
			seen[seen_count] = flag
			seen_count += 1
		}
		switch flag {
		case "--plan", "--offline-plan":
			if cmd.mode != .Invalid {return {}, false}
			cmd.mode = .Preview if flag == "--plan" else .Offline_Plan
			continue
		case "--allow-paid":
			cmd.rights.paid = true
			continue
		}
		if !strings.has_prefix(flag, "--") || index == len(args) || args[index] == "" {return {}, false}
		value := args[index]
		index += 1
		switch flag {
		case "--account": cmd.account = value
		case "--grant": grant = value
		case "--reader-account": cmd.rights.reader_account = value
		case "--reader-grant": reader_grant = value
		case "--related-grant":
			if related_count == len(related) {return {}, false}
			name, marker, account := strings.partition(value, "@")
			if marker == "" || !spec.account_valid(account) {return {}, false}
			related[related_count], related_ops[related_count] = account, name
			related_count += 1
		case "--snapshot": cmd.snapshot = value
		case "--step": cmd.step = value
		case "--apply":
			if cmd.mode != .Invalid {return {}, false}
			cmd.mode = .Apply
			apply = value
		case "--confirm": confirm = value
		case "--status":
			if cmd.mode != .Invalid || !decode_hex(value, cmd.intent[:]) {return {}, false}
			cmd.mode = .Status
		case "--confirm-customer-id": cmd.assertions.customer_id = value
		case "--confirm-resource-name": cmd.assertions.resource_name = value
		case "--confirm-manager-customer-id": cmd.assertions.manager_customer_id = value
		case "--confirm-client-customer-id": cmd.assertions.client_customer_id = value
		case:
			known := false
			for field in spec.Field {
				if field != .Invalid && spec.field_name(field) == flag[2:] {
					fields[field] = value
					known = true
					break
				}
			}
			if !known {return {}, false}
		}
	}
	if grant != row.name {return {}, false}
	if cmd.mode == .Invalid {
		#partial switch row.effect {
		case .Read: cmd.mode = .Read
		case .Validate: cmd.mode = .Validate
		case .Local_Plan: cmd.mode = .Offline_Plan
		}
	}
	if row.effect == .Local_Plan && cmd.mode == .Preview {cmd.mode = .Offline_Plan}
	if cmd.snapshot != "" || cmd.step != "" {
		if cmd.mode != .Preview {return {}, false}
		cmd.mode = .Saved_Preview
	}
	if cmd.mode == .Apply {
		approval, parsed := parse_approval(apply, confirm)
		if !parsed {return {}, false}
		cmd.approval = approval
	} else if confirm != "" || apply != "" {return {}, false}

	if row.shape == .Link && cmd.mode != .Offline_Plan && cmd.mode != .Status {
		if reader_grant != LOOKUP_GRANT || related_count != 3 ||
		   related_ops != ([3]string{row.name, row.name, LOOKUP_GRANT}) {return {}, false}
		cmd.rights.client_account, cmd.rights.developer_account, cmd.rights.lookup_developer_account = related[0], related[1], related[2]
	} else {
		if reader_grant != "" {return {}, false}
		if row.product == .Ads && cmd.mode != .Offline_Plan && cmd.mode != .Status {
			if related_count > 1 || related_count == 1 && related_ops[0] != row.name {return {}, false}
			if related_count == 0 && (row.effect != .Read || row.shape == .Lookup) {return {}, false}
			cmd.rights.developer_account = related[0]
		} else if related_count != 0 {return {}, false}
	}
	if cmd.mode == .Status || cmd.mode == .Saved_Preview {
		if fields != {} {return {}, false}
	} else {
		operands, decoded := spec.make_operands(cmd.id, fields)
		if !decoded {return {}, false}
		cmd.operands = operands
	}
	if !valid(cmd) && !requires_developer(cmd) {return {}, false}
	return cmd, true
}

// A historically well-formed reader request with missing Ads developer
// authority is an account refusal. The execution boundary still requires
// the explicit secondary binding.
requires_developer :: proc(cmd: Command) -> bool {
	row := spec.get(cmd.id)
	if row.product != .Ads || row.effect != .Read || row.shape == .Lookup || cmd.rights != {} ||
	   !spec.account_valid(cmd.account) || cmd.approval != {} || cmd.assertions != {} || cmd.intent != {} {return false}
	if cmd.mode == .Read {
		return cmd.snapshot == "" && cmd.step == "" && spec.validate(cmd.id, cmd.operands) == .Valid
	}
	return cmd.mode == .Saved_Preview && cmd.snapshot != "" && cmd.step != "" && cmd.operands == nil
}

parse_approval :: proc(token, confirm: string) -> (effects.Approval, bool) {
	out: effects.Approval
	if !decode_hex(token, out.id[:]) || !decode_hex(confirm, out.confirm[:]) ||
	   out.id == {} || out.confirm == {} {return {}, false}
	return out, true
}

decode_hex :: proc(text: string, out: []u8) -> bool {
	if len(text) != len(out) * 2 {return false}
	hex := "0123456789abcdef"
	for &value, i in out {
		hi, lo := strings.index_byte(hex, text[2*i]), strings.index_byte(hex, text[2*i+1])
		if hi < 0 || lo < 0 {return false}
		value = u8(hi * 16 + lo)
	}
	return true
}

encode_hex :: proc(data, out: []u8) -> string {
	if len(data) > len(out) / 2 {return ""}
	hex := "0123456789abcdef"
	for value, i in data {
		out[i*2], out[i*2+1] = hex[value >> 4], hex[value & 15]
	}
	return string(out[:len(data)*2])
}
