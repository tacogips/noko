#+build darwin
package runhost

// noko session list --store ROOT [--workflow ID] [--status S] [--limit N]
//                   [--after ID64] [--scope local] [--output json|table]
// noko session latest --store ROOT [--workflow ID] [--scope local]
//                   [--output json|table]
// Everything is parsed before anything is opened. Usage errors exit 2, read
// failures exit 1 and both leave stdout empty. The response is built whole.

import fr "../flowrun"
import sd "../sessiondirectory"
import "core:mem"

@(private)
Directory_Output :: enum u8 {
	Default,
	Json,
	Table,
}

@(private)
directory_parse :: proc(args: []string) -> (root: string, request: sd.Request, output: Directory_Output, ok: bool) {
	if len(args) < 3 || len(args) % 2 != 1 || args[1] != "--store" || !root_spelling_ok(args[2]) {return}
	switch args[0] {
	case "list":
		request = {op = .List, limit = sd.DEFAULT_LIMIT}
	case "latest":
		request = {op = .Latest}
	case:
		return
	}
	latest := request.op == .Latest
	seen_limit, seen_scope := false, false
	for i := 3; i < len(args); i += 2 {
		value := args[i + 1]
		switch args[i] {
		case "--workflow":
			if _, has := request.workflow.?; has || !sd.workflow_ok(value) {return}
			request.workflow = value
		case "--status":
			_, has := request.status.?
			status, known := sd.status_parse(value)
			if latest || has || !known {return}
			request.status = status
		case "--limit":
			limit, valid := canonical_u64(value)
			if latest || seen_limit || !valid || limit > sd.MAX_PAGE {return}
			seen_limit, request.limit = true, int(limit)
		case "--after":
			after, valid := canonical_run_id(value)
			if latest || request.after != 0 || !valid {return}
			request.after = after
		case "--scope":
			if seen_scope || value != "local" {return}
			seen_scope = true
		case "--output":
			if output != .Default {return}
			switch value {
			case "json":
				output = .Json
			case "table":
				output = .Table
			case:
				return
			}
		case:
			return
		}
	}
	return args[2], request, output, true
}

// The workflow grammar needs no JSON escaping.
@(private)
directory_item_json :: proc(b: ^Builder, item: ^sd.Item) {
	bput(b, "{\"sessionId\":\"")
	bput_u64(b, item.run_id)
	bput(b, "\",\"workflowId\":\"")
	bput(b, string(item.workflow[:item.workflow_len]))
	bput(b, "\",\"status\":\"")
	bput(b, sd.status_name(item.status))
	bput(b, "\"}")
}

@(private)
directory_format :: proc(b: ^Builder, page: ^sd.Page, op: sd.Op, output: Directory_Output) {
	if output == .Table {
		bput(b, "SESSION\tWORKFLOW\tSTATUS\n")
		for i in 0 ..< page.count {
			item := &page.items[i]
			bput_u64(b, item.run_id)
			bput(b, "\t")
			bput(b, string(item.workflow[:item.workflow_len]))
			bput(b, "\t")
			bput(b, sd.status_title(item.status))
			bput(b, "\n")
		}
		return
	}
	if op == .Latest && output == .Json {
		if page.count == 0 {bput(b, "null")} else {directory_item_json(b, &page.items[0])}
		bput(b, "\n")
		return
	}
	bput(b, "[")
	for i in 0 ..< page.count {
		if i > 0 {bput(b, ",")}
		directory_item_json(b, &page.items[i])
	}
	bput(b, "]\n")
}

session_directory_main :: proc(args: []string) -> int {
	root, request, output, ok := directory_parse(args)
	if !ok {
		_ = fr.native_write(.Err, "noko session: error: usage\n")
		return 2
	}
	page, reason := session_directory(root, request, context.allocator)
	if reason != .None {
		_ = fr.native_write(.Err, "noko session: error: directory unavailable\n")
		return 1
	}
	storage: [1 << 15]u8
	defer mem.zero_explicit(&storage, size_of(storage))
	b := Builder{buf = storage[:], ok = true}
	directory_format(&b, &page, request.op, output)
	if !b.ok || !fr.native_write(.Out, string(storage[:b.n])) {
		_ = fr.native_write(.Err, "noko session: error: write failed\n")
		return 1
	}
	return 0
}
