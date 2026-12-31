package googleanalytics

import "core:mem"
import "core:strconv"
import "core:strings"
import auth "../auth"
import effects "../soceffects"
import spec "spec"

Mode :: enum u8 {Invalid, Read, Plan, Apply, Status, Saved_Preview}
Command :: struct {
	mode: Mode,
	id: spec.ID,
	account: string,
	operands: spec.Operands,
	approval: effects.Approval,
	source_binding: effects.Digest,
	assertion: string,
	deletion: bool,
	snapshot, step: string,
}

parse :: proc(argv: []string, scratch: mem.Allocator) -> (Command, bool) {
	if len(argv) == 0 do return {}, false
	id := spec.resolve(argv[0])
	if id == 0 do return {}, false
	row := spec.get(id)
	cmd := Command{id = id}
	args: spec.Arguments
	grant: string
	plan, allow_delete, selection, apply, status, confirm, assertion, snapshot, step: bool
	for i := 1; i < len(argv); i += 1 {
		flag := argv[i]
		switch flag {
		case "--plan":
			if plan do return {}, false
			plan = true
			continue
		case "--allow-delete":
			if allow_delete do return {}, false
			allow_delete = true
			continue
		}
		if i+1 == len(argv) do return {}, false
		i += 1
		text := argv[i]
		if text == "" do return {}, false
		switch flag {
		case "--account":
			if cmd.account != "" || !auth.valid_name(text) do return {}, false
			cmd.account = text
		case "--grant":
			if grant != "" || text != row.name do return {}, false
			grant = text
		case "--select":
			if selection do return {}, false
			selection = true
			args.select = spec.Selection(text)
		case "--snapshot":
			if snapshot do return {}, false
			snapshot = true
			cmd.snapshot = text
		case "--step":
			if step do return {}, false
			step = true
			cmd.step = text
		case "--confirm-name":
			if assertion do return {}, false
			assertion = true
			cmd.assertion = text
		case "--apply", "--status":
			if apply || status || !parse_hex(text, cmd.approval.id[:]) do return {}, false
			apply, status = flag == "--apply", flag == "--status"
		case "--confirm":
			if confirm || !parse_hex(text, cmd.approval.confirm[:]) do return {}, false
			confirm = true
		case:
			found := false
			for desc in row.arguments {
				if desc.name == "account" {
					if flag != "--target-account" do continue
				} else if !flag_matches(flag, desc.name) {
					continue
				}
				if spec.find(args, desc.name) != nil || int(args.count) == len(args.args) do return {}, false
				value, ok := decode_argument(desc, text, scratch)
				if !ok do return {}, false
				args.args[args.count] = {desc.name, value}
				args.count += 1
				found = true
				break
			}
			if !found do return {}, false
		}
	}
	if cmd.account == "" || grant == "" || allow_delete != (row.effect == .Delete) do return {}, false
	cmd.deletion = allow_delete
	if snapshot || step {
		if !snapshot || !step || !plan || status || apply || confirm || assertion || selection || args.count != 0 do return {}, false
		cmd.mode = .Saved_Preview
		return cmd, true
	}
	if status {
		if plan || apply || confirm || assertion || selection || args.count != 0 || row.effect == .Read do return {}, false
		cmd.mode = .Status
		return cmd, true
	}
	cmd.operands = spec.pack(row.effect, args)
	if spec.validate(id, cmd.operands) != .Ok do return {}, false
	switch row.effect {
	case .Read:
		if plan || apply || confirm || assertion do return {}, false
		cmd.mode = .Read
	case .Write, .Delete:
		if apply == plan || confirm != apply || assertion != (apply && row.effect == .Delete) do return {}, false
		if assertion && cmd.assertion != spec.resource(args, row) do return {}, false
		cmd.mode = .Apply if apply else .Plan
	case .Invalid: return {}, false
	}
	return cmd, true
}

@(private)
flag_matches :: proc(argument, name: string) -> bool {
	if !strings.has_prefix(argument, "--") do return false
	flag := argument[2:]
	i := 0
	for original in transmute([]u8)name {
		c := original
		if c >= 'A' && c <= 'Z' {
			if i == len(flag) || flag[i] != '-' do return false
			i += 1
			c += 32
		}
		if i == len(flag) || flag[i] != c do return false
		i += 1
	}
	return i == len(flag)
}

decode_argument :: proc(desc: spec.Argument, text: string, scratch: mem.Allocator) -> (spec.Value, bool) {
	switch desc.kind {
	case .Resource, .Text: return text, true
	case .Flag:
		if text == "true" || text == "false" do return text == "true", true
	case .Json: return spec.JSON(text), true
	case .Texts: return spec.Texts(text), true
	case .Page:
		node, result := effects.decode_json(text, effects.json_bounds(spec.MAX_DOCUMENT), scratch)
		if result != .Valid || node.kind != .Object do return nil, false
		page: spec.Page
		for key, i in node.keys {
			child := node.items[i]
			switch key {
			case "pageSize":
				if child.kind != .Number do return nil, false
				size, valid := strconv.parse_u64(child.text)
				if !valid || size == 0 || size > u64(max(u16)) do return nil, false
				page.size = u16(size)
			case "nextPageToken":
				if child.kind != .String || child.text == "" do return nil, false
				page.token = child.text
			case: return nil, false
			}
		}
		return page, true
	}
	return nil, false
}

parse_hex :: proc(text: string, output: []u8) -> bool {
	if len(text) != len(output)*2 do return false
	nonzero := false
	for i in 0..<len(output) {
		left, right := hex_value(text[2*i]), hex_value(text[2*i+1])
		if left < 0 || right < 0 do return false
		output[i] = u8(left*16+right)
		nonzero = nonzero || output[i] != 0
	}
	return nonzero
}

@(private)
hex_value :: proc(c: u8) -> int {
	switch c {
	case '0'..='9': return int(c-'0')
	case 'a'..='f': return int(c-'a')+10
	}
	return -1
}
