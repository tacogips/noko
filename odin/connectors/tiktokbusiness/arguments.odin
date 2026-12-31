package tiktokbusiness

import "core:mem"
import "core:strconv"
import "core:strings"
import spec "spec"
import fx "../soceffects"

Mode :: enum u8 {Invalid, Read, Preview, Apply, Status, Snapshot}
Option :: enum u8 {
	Invalid, Account, Grant, API_Version, Advertiser, IDs, Page, Size, Request, Input,
	Read_Grant, Resource, Family, Status, Confirm_Status, Apply, Confirm, Snapshot,
	Step, Related, After_Receipt,
}
Command :: struct {
	id: spec.ID,
	mode: Mode,
	account, app_account, input, file_grant: string,
	grant, app_grant: string,
	operands: spec.Operands,
	approval: fx.Approval,
	snapshot, step, confirm_status: string,
	page, size: u32, // optional report-file pagination overrides
}

@(private)
option :: proc(s: string) -> Option {
	switch s {
	case "--account", "--profile": return .Account
	case "--grant": return .Grant
	case "--api-version": return .API_Version
	case "--advertiser-id": return .Advertiser
	case "--ids": return .IDs
	case "--page": return .Page
	case "--page-size": return .Size
	case "--request": return .Request
	case "--input", "--request-file": return .Input
	case "--read-grant": return .Read_Grant
	case "--resource-id": return .Resource
	case "--resource-family": return .Family
	case "--status": return .Status
	case "--confirm-status": return .Confirm_Status
	case "--apply": return .Apply
	case "--confirm": return .Confirm
	case "--snapshot": return .Snapshot
	case "--step": return .Step
	case "--related-grant": return .Related
	case "--after-receipt": return .After_Receipt
	}
	return .Invalid
}

hex_decode :: proc(value: string, out: []u8) -> bool {
	if len(value) != 2*len(out) {return false}
	for i in 0..<len(out) {
		a, b := digit(value[2*i]), digit(value[2*i+1])
		if a < 0 || b < 0 {return false}
		out[i] = u8(a*16 + b)
	}
	return true
}

@(private)
digit :: proc(b: u8) -> int {
	switch b {
	case '0'..='9': return int(b-'0')
	case 'a'..='f': return int(b-'a')+10
	}
	return -1
}

input_path :: spec.file_path

update_operands :: proc(id: spec.ID, update: spec.Update) -> spec.Operands {
	#partial switch id {
	case .Campaigns_Status_Update: return spec.Campaign_Update(update)
	case .Adgroups_Status_Update: return spec.Adgroup_Update(update)
	case .Ads_Status_Update: return spec.Ad_Update(update)
	case: return nil
	}
}

update_value :: proc(operands: spec.Operands) -> spec.Update {
	#partial switch value in operands {
	case spec.Campaign_Update: return spec.Update(value)
	case spec.Adgroup_Update: return spec.Update(value)
	case spec.Ad_Update: return spec.Update(value)
	}
	return {}
}

// Returned strings borrow argv and the caller's scratch arena.
parse :: proc(args: []string, scratch: mem.Allocator) -> (Command, bool) {
	id, used := spec.select(args)
	if used == 0 {return {}, false}
	row := spec.get(id)
	v: [Option]string
	seen: bit_set[Option]
	preview := false
	for i := used; i < len(args); {
		if args[i] == "--plan" {
			if preview {return {}, false}
			preview = true
			i += 1
			continue
		}
		key := option(args[i])
		if key == .Invalid || key in seen || i+1 == len(args) ||
		   args[i+1] == "" || strings.has_prefix(args[i+1], "--") {return {}, false}
		v[key] = args[i+1]
		seen += {key}
		i += 2
	}
	if !spec.alias_valid(v[.Account]) || v[.Grant] != row.name ||
	   (.API_Version in seen && v[.API_Version] != spec.API_VERSION) {return {}, false}
	seen -= {.Account, .Grant, .API_Version}
	cmd := Command{id = id, account = v[.Account], grant = v[.Grant]}
	if .Related in seen {
		name, separator, account := strings.partition(v[.Related], "@")
		if id != .Advertisers_List || name != row.name || separator == "" ||
		   !spec.alias_valid(account) || account == cmd.account {return {}, false}
		cmd.app_account, cmd.app_grant = account, name
		seen -= {.Related}
	}
	if id == .Advertisers_List && cmd.app_account == "" {return {}, false}
	if .Snapshot in seen || .Step in seen {
		if .Read_Grant in seen {
			if id != .Reports_Integrated || !input_path(v[.Read_Grant]) {return {}, false}
			cmd.file_grant = v[.Read_Grant]
			seen -= {.Read_Grant}
		}
		if !preview || seen != {.Snapshot, .Step} {return {}, false}
		cmd.mode, cmd.snapshot, cmd.step = .Snapshot, v[.Snapshot], v[.Step]
		return cmd, true
	}
	if row.role == .Writer {
		if !preview && seen == {.Status} && hex_decode(v[.Status], cmd.approval.id[:]) && cmd.approval.id != {} {
			cmd.mode = .Status
			return cmd, true
		}
		base: bit_set[Option] = {.Advertiser, .Resource, .Family, .Status}
		if preview {
			if seen - {.After_Receipt} != base {return {}, false}
			cmd.mode = .Preview
		} else {
			if seen - {.After_Receipt} != base + {.Apply, .Confirm, .Confirm_Status} || v[.Status] != v[.Confirm_Status] ||
			   !hex_decode(v[.Apply], cmd.approval.id[:]) || !hex_decode(v[.Confirm], cmd.approval.confirm[:]) ||
			   cmd.approval.id == {} || cmd.approval.confirm == {} {return {}, false}
			cmd.mode, cmd.confirm_status = .Apply, v[.Confirm_Status]
		}
		cmd.operands = update_operands(id, {v[.Advertiser], v[.Resource], v[.Family], v[.Status], v[.After_Receipt]})
		return cmd, spec.validate(id, cmd.operands) == .Ok
	}
	if preview {return {}, false}
	cmd.mode = .Read
	if .Input in seen {
		if id != .Reports_Integrated || .Request in seen || .IDs in seen ||
		   seen - {.Input, .Read_Grant, .Advertiser, .Page, .Size} != {} ||
		   v[.Input] != v[.Read_Grant] || !input_path(v[.Input]) || !spec.decimal_id(v[.Advertiser]) {
			return {}, false
		}
		cmd.input, cmd.file_grant = v[.Input], v[.Read_Grant]
		cmd.operands = spec.Report_File{advertiser = v[.Advertiser], file = {path = cmd.input}}
		if .Page in seen {
			n, ok := unsigned(v[.Page], spec.PAGE_LIMIT)
			if !ok || n == 0 {return {}, false}
			cmd.page = u32(n)
		}
		if .Size in seen {
			n, ok := unsigned(v[.Size], spec.PAGE_SIZE_LIMIT)
			if !ok || n == 0 {return {}, false}
			cmd.size = u32(n)
		}
		return cmd, true
	}
	if seen - {.Advertiser, .IDs, .Page, .Size, .Request} != {} {return {}, false}
	if id == .Advertisers_List && seen - {.Request} != {} {return {}, false}
	if id == .Advertisers_Get && seen - {.Request, .Advertiser} != {} {return {}, false}
	if id == .Reports_Integrated && .IDs in seen {return {}, false}
	raw := v[.Request] if .Request in seen else "{}"
	cmd.operands = parse_read(id, raw, v[.Advertiser], v[.IDs], v[.Page], v[.Size], scratch)
	return cmd, spec.validate(id, cmd.operands) == .Ok
}

@(private)
unsigned :: proc(s: string, limit: u64 = max(u64)) -> (u64, bool) {
	if s == "" {return 0, false}
	for c in s {if c < '0' || c > '9' {return 0, false}}
	n, ok := strconv.parse_u64(s, 10)
	return n, ok && n <= limit
}

@(private)
text_member :: proc(node: fx.JSON_Node, key: string) -> string {
	value, found := fx.json_member(node, key)
	return value.text if found && value.kind == .String else ""
}

@(private)
paged_args :: proc(node: fx.JSON_Node, page, size: string) -> (spec.Pagination, bool) {
	result := spec.Pagination{1, 100}
	for key, i in ([]string{"page", "page_size"}) {
		explicit := page if i == 0 else size
		value, found := fx.json_member(node, key)
		if !found && explicit == "" {continue}
		if found && (explicit != "" || value.kind != .Number) {return {}, false}
		number, ok := unsigned(value.text if found else explicit, spec.PAGE_LIMIT)
		if !ok {return {}, false}
		if i == 0 {result.page = u32(number)} else {result.size = u32(number)}
	}
	return result, spec.page_valid(result)
}

@(private)
text_array :: proc(node: fx.JSON_Node, out: []string) -> (int, bool) {
	if node.kind != .Array || len(node.items) < 1 || len(node.items) > len(out) {return 0, false}
	for item, i in node.items {
		if item.kind != .String {return 0, false}
		out[i] = item.text
	}
	return len(node.items), true
}

// Reads the original provider-neutral request shape with historical snake_case keys.
parse_read :: proc(id: spec.ID, raw, advertiser, ids, page, size: string, scratch: mem.Allocator) -> spec.Operands {
	node, decoded := fx.decode_json(raw, fx.json_bounds(spec.INPUT_LIMIT), scratch)
	if decoded != .Valid || node.kind != .Object {return nil}
	for key in node.keys {
		switch key {
		case "advertiser_id": if id == .Advertisers_List || advertiser != "" {return nil}
		case "page", "page_size": if id < .Campaigns_List || id > .Reports_Integrated {return nil}
		case "filtering": if spec.get(id).id_key == "" || ids != "" || id > .Ads_List {return nil}
		case "start_date", "end_date", "data_level", "dimensions", "metrics":
			if id != .Reports_Integrated {return nil}
		case: return nil
		}
	}
	if id == .Advertisers_List {return spec.Advertiser_List{}}
	target := advertiser
	if target == "" {target = text_member(node, "advertiser_id")}
	if id == .Advertisers_Get {return spec.Advertiser_Get{target}}
	paging, valid := paged_args(node, page, size)
	if !valid {return nil}
	if id == .Reports_Integrated {
		report := spec.Report{advertiser = target, start_date = text_member(node, "start_date"),
			end_date = text_member(node, "end_date"), level = text_member(node, "data_level"), page = paging}
		for key in ([]string{"dimensions", "metrics"}) {
			value, found := fx.json_member(node, key)
			if !found {return nil}
			dst := report.dimensions[:] if key == "dimensions" else report.metrics[:]
			n, ok := text_array(value, dst)
			if !ok {return nil}
			if key == "dimensions" {report.dimension_count = n} else {report.metric_count = n}
		}
		return report
	}
	list := spec.Campaigns{advertiser = target, page = paging}
	if filtering, exists := fx.json_member(node, "filtering"); exists {
		if filtering.kind != .Object || len(filtering.keys) != 1 || filtering.keys[0] != spec.get(id).id_key {return nil}
		count, ok := text_array(filtering.items[0], list.selection.ids[:])
		if !ok {return nil}
		list.selection.count = count
	} else if ids != "" {
		rest := ids
		for {
			token, comma, tail := strings.partition(rest, ",")
			if list.selection.count == spec.ID_COUNT || token == "" {return nil}
			list.selection.ids[list.selection.count] = token
			list.selection.count += 1
			if comma == "" {break}
			rest = tail
		}
	}
	#partial switch id {
	case .Campaigns_List: return list
	case .Adgroups_List: return spec.Adgroups(list)
	case .Ads_List: return spec.Ads(list)
	case: return nil
	}
}
