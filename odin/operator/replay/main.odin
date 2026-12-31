package main

// Replay runner for odin/operator/discovery.qnt.
//
// tests/quint_check.py converts each ITF trace into one tab separated line per state with
// the typed inputs and the recorded answer. This runner applies each line to the
// public production procedures operator.lookup and operator.at and compares hit,
// ID, ordinal, group, grant, effects, result and bounds, init line included.
// A malformed line is a decode fault with a fixed message and never reaches
// production. Memory is checked with a tracking allocator.
//
// -define:OP_MUTANT=NAME perturbs the observation only, never the production
// package, so a correct trace must diverge under each named mutant.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import operator "../"

MUTANT :: #config(OP_MUTANT, "")
FIELDS :: 11
MAX_LINE :: 4096
// The modeled table size. Storage rows and the rows from INDEX_FIRST up to the
// work additions, and the service rows, record their whole limit. The others record excerpts.
COUNT :: 181
CONNECTOR_FIRST :: 159
SERVICE_FIRST :: 149
WORKER_LAST :: 118
STORAGE_FIRST :: 119
EVENT_ADDITIONS_FIRST :: 124
INDEX_FIRST :: 126
WORK_ADDITIONS_FIRST :: 139

Step :: struct {
	op:      string,
	key:     string,
	idx:     int,
	hit:     bool,
	id:      string,
	ordinal: int,
	group:   string,
	grant:   string,
	effects: string,
	result:  string,
	bound:   string,
}

decode :: proc(line: string) -> (s: Step, ok: bool) {
	if len(line) > MAX_LINE {
		return {}, false
	}
	parts := strings.split(line, "\t", context.temp_allocator)
	if len(parts) != FIELDS {
		return {}, false
	}
	if parts[0] != "init" && parts[0] != "lookup" && parts[0] != "select" {
		return {}, false
	}
	idx, idx_ok := strconv.parse_int(parts[2], 10)
	ordinal, ord_ok := strconv.parse_int(parts[5], 10)
	if !idx_ok || !ord_ok || (parts[3] != "true" && parts[3] != "false") {
		return {}, false
	}
	return Step{parts[0], parts[1], idx, parts[3] == "true", parts[4], ordinal, parts[6], parts[7], parts[8], parts[9], parts[10]}, true
}

// The production answer, optionally perturbed by the named mutant.
produce :: proc(s: Step) -> (e: operator.Entry, found: bool) {
	switch s.op {
	case "lookup":
		e, found = operator.lookup(s.key)
	case "select":
		e, found = operator.at(s.idx)
	case:
		return {}, false
	}
	if !found {
		return
	}
	when MUTANT == "swapped_mounts" {
		if e.op == .Serve_Runtime_Events {
			e, _ = operator.at(int(operator.Operation.Serve_Runtime_Models))
		} else if e.op == .Serve_Runtime_Models {
			e, _ = operator.at(int(operator.Operation.Serve_Runtime_Events))
		}
	} else when MUTANT == "shifted_lineage" {
		if e.op == .Session_Lineage {
			e, _ = operator.at(int(operator.Operation.Workflow_Rerun))
		}
	} else when MUTANT == "dropped_launch" {
		e.effect -= {.Launches}
	} else when MUTANT == "writable_read" {
		if e.op == .Serve_Session_Diff {
			e.effect += {.Writes_Store}
		}
	} else when MUTANT == "writable_inspect" {
		if e.op == .Worker_Inspect {
			e.effect += {.Writes_Store}
		}
	} else when MUTANT == "launching_reconcile" {
		if e.op == .Workflow_Reconcile {
			e.effect += {.Launches}
		}
	} else when MUTANT == "diff_64k" {
		e.limit, _ = strings.replace_all(e.limit, "512 KiB", "64 KiB", context.temp_allocator)
		e.condition, _ = strings.replace_all(e.condition, "512 KiB", "64 KiB", context.temp_allocator)
	} else when MUTANT == "shifted_storage" {
		if e.group == .Storage {
			e, _ = operator.at(int(e.op) - 1)
		}
	} else when MUTANT == "writable_get" {
		if e.op == .Storage_Get {
			e.effect += {.Writes_Store}
		}
	} else when MUTANT == "storage_grant" {
		if e.op == .Storage_Get {
			e.grant = .Store_Write
		}
	} else when MUTANT == "storage_limit" {
		// The recorded limit stays a substring, so only an exact comparison sees this.
		if e.op == .Storage_Get {
			e.limit = strings.concatenate({e.limit, " or more"}, context.temp_allocator)
		}
	} else when MUTANT == "dropped_reconcile_write" {
		if e.op == .Events_Reconcile {
			e.effect -= {.Writes_Store}
		}
	} else when MUTANT == "dropped_hook_listen" {
		if e.op == .Hook_Intake {
			e.effect -= {.Listens}
		}
	} else when MUTANT == "swapped_additions" {
		if e.op == .Events_Reconcile {
			e, _ = operator.at(int(operator.Operation.Hook_Intake))
		} else if e.op == .Hook_Intake {
			e, _ = operator.at(int(operator.Operation.Events_Reconcile))
		}
	} else when MUTANT == "weak_reconcile_bound" {
		e.limit, _ = strings.replace_all(e.limit, "one event per request", "16 events per request", context.temp_allocator)
	} else when MUTANT == "weak_hook_bound" {
		e.limit, _ = strings.replace_all(e.limit, "body at most 32768", "body at most 65536", context.temp_allocator)
	} else when MUTANT == "writable_query" {
		if e.op == .Search_Index_Query {
			e.effect += {.Writes_Store}
		}
	} else when MUTANT == "routine_grant" {
		if e.op == .Routine_Inspect {
			e.grant = .Store_Write
		}
	} else when MUTANT == "swapped_service" {
		if e.op == .Service_Discover {
			e, _ = operator.at(int(operator.Operation.Service_Serve))
		} else if e.op == .Service_Serve {
			e, _ = operator.at(int(operator.Operation.Service_Discover))
		}
	} else when MUTANT == "writable_service_discover" {
		if e.op == .Service_Discover {
			e.effect += {.Writes_Store}
		}
	} else when MUTANT == "dropped_service_listen" {
		if e.op == .Service_Serve {
			e.effect -= {.Listens}
		}
	} else when MUTANT == "service_serve_grant" {
		if e.op == .Service_Serve {
			e.grant = .None
		}
	} else when MUTANT == "dropped_key_list_write" {
		if e.op == .Service_Key_List {
			e.effect -= {.Writes_Store}
		}
	} else when MUTANT == "dropped_client_network" {
		if e.op == .Serve_Client_Status {
			e.effect -= {.Network}
		}
	} else when MUTANT == "weak_service_bound" {
		if e.op == .Service_Serve {
			e.limit, _ = strings.replace_all(e.limit, "256 KiB response", "512 KiB response", context.temp_allocator)
		}
	}
	return
}

effects_csv :: proc(fx: operator.Effects) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	first := true
	for f in operator.Effect {
		if f in fx {
			if !first {
				strings.write_string(&b, ",")
			}
			strings.write_string(&b, reflect.enum_string(f))
			first = false
		}
	}
	return strings.to_string(b)
}

mismatch :: proc(path: string, n: int, field: string) -> bool {
	fmt.eprintfln("MISMATCH %s line %d field %s", path, n, field)
	return false
}

// The fields a state without an answer must record.
unanswered :: proc(s: Step) -> bool {
	return !s.hit && s.ordinal == -1 && s.id == "" && s.group == "-" && s.grant == "-" && s.effects == "-" && s.result == "-" && s.bound == "-"
}

// The production table size and both ends, apart from any recorded trace.
boundaries :: proc() -> bool {
	if operator.count() != COUNT {
		return false
	}
	worker, worker_ok := operator.at(WORKER_LAST)
	keys, keys_ok := operator.at(151)
	managed, managed_ok := operator.at(CONNECTOR_FIRST - 1)
	first, first_ok := operator.at(CONNECTOR_FIRST)
	last, last_ok := operator.at(COUNT - 1)
	reconcile, reconcile_ok := operator.at(148)
	discover, discover_ok := operator.at(SERVICE_FIRST)
	serve, serve_ok := operator.at(SERVICE_FIRST + 1)
	_, past := operator.at(COUNT)
	_, beyond := operator.at(COUNT + 1)
	_, before := operator.at(-1)
	return worker_ok && int(worker.op) == WORKER_LAST &&
	       managed_ok && managed.index == 158 && managed.op == .Serve_Client_Status &&
	       first_ok && first.index == CONNECTOR_FIRST && first.op == .Connector &&
	       first.id == "noko.connector.google-service.projects.list" &&
	       last_ok && last.index == COUNT - 1 && last.op == .Connector &&
	       last.id == "noko.connector.google-service.billing.unlink" &&
	       keys_ok && keys.op == .Service_Key_List && serve_ok && serve.op == .Service_Serve &&
	       reconcile_ok && reconcile.op == .Workflow_Reconcile && discover_ok && discover.op == .Service_Discover &&
	       !past && !beyond && !before
}

replay_file :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("DECODE %s unreadable", path)
		return false
	}
	defer delete(data)
	lines := strings.split(string(data), "\n", context.temp_allocator)
	steps := 0
	for line, i in lines {
		if len(line) == 0 {
			continue
		}
		s, ok := decode(line)
		if !ok {
			fmt.eprintfln("DECODE %s line %d malformed", path, i + 1)
			return false
		}
		if (steps == 0) != (s.op == "init") {
			fmt.eprintfln("DECODE %s line %d init must be first and only first", path, i + 1)
			return false
		}
		steps += 1
		if s.op == "init" {
			// The model starts with no answer; nothing is applied to production.
			if !unanswered(s) || s.key != "" || s.idx != -1 {
				return mismatch(path, i + 1, "init")
			}
			continue
		}
		e, found := produce(s)
		if found != s.hit {
			return mismatch(path, i + 1, "hit")
		}
		if !found {
			if len(e.id) != 0 || !unanswered(s) {
				return mismatch(path, i + 1, "miss")
			}
			continue
		}
		if e.id != s.id {
			return mismatch(path, i + 1, "id")
		}
		if e.index != s.ordinal {
			return mismatch(path, i + 1, "ordinal")
		}
		if int(e.op) != min(s.ordinal, CONNECTOR_FIRST) {
			return mismatch(path, i + 1, "operation kind")
		}
		if s.group != "*" && reflect.enum_string(e.group) != s.group {
			return mismatch(path, i + 1, "group")
		}
		grant := reflect.enum_string(e.grant)
		if e.op == .Connector {
			if e.grant != .Connector_Operation {
				return mismatch(path, i + 1, "connector grant kind")
			}
			grant = e.grant_text
		}
		if s.grant != "*" && grant != s.grant {
			return mismatch(path, i + 1, "grant")
		}
		if s.effects != "*" && effects_csv(e.effect) != s.effects {
			return mismatch(path, i + 1, "effects")
		}
		if s.result != "*" && reflect.enum_string(e.result) != s.result {
			return mismatch(path, i + 1, "result")
		}
		whole := (s.ordinal >= STORAGE_FIRST && s.ordinal < EVENT_ADDITIONS_FIRST) || (s.ordinal >= INDEX_FIRST && s.ordinal < WORK_ADDITIONS_FIRST) || s.ordinal >= SERVICE_FIRST
		if whole {
			if e.limit != s.bound {
				return mismatch(path, i + 1, "bound")
			}
		} else if s.bound != "*" && !strings.contains(e.limit, s.bound) && !strings.contains(e.condition, s.bound) {
			return mismatch(path, i + 1, "bound")
		}
	}
	if steps == 0 {
		fmt.eprintfln("DECODE %s empty", path)
		return false
	}
	free_all(context.temp_allocator)
	return true
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := 0
	if len(os.args) < 2 {
		fmt.eprintln("DECODE no trace files")
		code = 1
	}
	if !boundaries() {
		fmt.eprintln("MISMATCH production count or boundary")
		code = 1
	}
	for path in os.args[1:] {
		if !replay_file(path) {
			code = 1
			break
		}
	}
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintfln("MEMORY %d leaked, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 1
	}
	mem.tracking_allocator_destroy(&track)
	if code != 0 {
		os.exit(code)
	}
	fmt.println("operator replay ok")
}
