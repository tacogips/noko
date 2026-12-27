package main

import q "../../../vendor/raven/quint-odin"
import sg "../../stepgrant"
import rs ".."

MIXED_BATCH :: `{"batchCount":2,"itemCount":2,"items":[[{"deps":[],"id":"z"}],[{"deps":[],"id":"a"}]],"receipt":{"batchDigests":["cefeb1a9d63fca6afa6604dcacfcc67419ad01814b6cc3ece90227f4eae033e0","ddc7533926e9ec7ec411e02738d57083beef8a73d981aec9d191f23c7e35e98b"],"context":null,"identityKey":"id","version":1}}`
MIXED_FAIL :: `{"status":"exited","code":7,"stdoutBytes":0,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":""}`
MIXED_GATHER :: `{"context":null,"itemCount":2,"items":[{"deps":[],"id":"z"},{"deps":[],"id":"a"}],"selectedCount":2}`

mixed_source :: proc() -> string {
	return `{"format":"noko-plan-2","id":"t","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"{}"},{"id":"s","kind":"data","data":{"op":"noko/array-batch","config":{"items":[{"id":"z","deps":[]},{"id":"a","deps":[]}],"size":1,"bindItems":true,"uniqueBy":"id"}}},{"id":"w","kind":"command","command":{"argv":["/usr/bin/true"],"output":"stdout","repeatable":true}},{"id":"e","kind":"workflow","workflow":{"id":"offline","inputAs":"text","parameter":"batch"}},{"id":"j","kind":"data","data":{"op":"noko/array-gather","config":{"groupId":"s","selectedIdsFrom":"/ids"}}}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"e","nodeId":"e"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","joinStepId":"j","fanoutDecl":{"itemsFrom":"/items","dependencies":{"branchIdFrom":"/0/id","dependsOnFrom":"/0/deps"},"failurePolicy":"collect-all","concurrency":2,"writeOwnership":{"mode":"shared-workspace"}},"indexTargets":[{"targetStepId":"w","retryFailed":true},{"targetStepId":"e","calleeDigest":"4ef13c30347b78ba7be3af78fd3781c541942c72571b768eeef327ba9023e95e"}]}},{"fromStepId":"seed","target":{"kind":"local","toStepId":"s"}}]}`
}

mixed_output :: proc(index: i64) -> string {
	return `{"ids":["z"]}` if index == 0 else `{"ids":["a"]}`
}

mixed_admission :: proc() -> bool {
	need := sg.Needs{.Command,.Plugin}
	for given in ([4]sg.Needs{{},{.Plugin},{.Command},{.Command,.Plugin,.Records}}) {
		if sg.admit_run(need,given) != .Refused {return false}
	}
	if sg.admit_run(need,need) != .Granted {return false}
	verdict, live := sg.admit_resume(need,need,true,false)
	denied, none := sg.admit_resume(need,need,false,false)
	_, stopped := sg.admit_resume(need,need,true,true)
	narrowed, allowed := sg.narrow(live,{.Plugin})
	return verdict == .Granted && live == need && denied == .Refused && none == {} &&
		stopped == {} && allowed && narrowed == {.Plugin}
}

mixed_grant_status :: proc(i: i64) -> string {
	options := [5]sg.Needs{{},{.Command},{.Plugin},{.Command,.Plugin},{.Command,.Plugin,.Records}}
	return "Granted" if sg.admit_run({.Command,.Plugin},options[i]) == .Granted else "Refused"
}

Mixed_Trace_Rows :: struct {
	items: [3]i64,
	n: int,
}

decode_mixed_rows :: proc(record: q.Record, name: string) -> (out: Mixed_Trace_Rows, err: q.Decode_Error) {
	items := q.expect_list(q.field_value(record,name)) or_return
	if len(items) > len(out.items) {return {}, bad(name)}
	for value, i in items {
		index := q.expect_int(value,i64) or_return
		if index < 0 || index > 1 {return {}, bad(name)}
		out.items[i] = index
	}
	out.n = len(items)
	return out, nil
}

compare_mixed :: proc(s: ^State, w: State_View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	generations: [2]u32
	launches, deliveries: Mixed_Trace_Rows
	for &row in s.history[:s.record_count] {
		for key in row.record.issued[:row.record.issued_count] {
			t := key.ticket
			want := u32(0)
			switch {
			case t.serial == 2: want = 1
			case t.wave != 0:
				want = 2+t.item
				ok = q.check_field(diffs,"mixed issue wave",u32(2),t.wave) && ok
				ok = q.check_field(diffs,"mixed issue index",true,t.item < 2) && ok
			case t.serial > 2: want = 4
			}
			ok = q.check_field(diffs,"mixed issued step",want,t.step) && ok
		}
		t := row.record.event.key.ticket
		if t.wave == 0 || t.item >= 2 {continue}
		if row.record.event.op == .Dispatch {
			if launches.n == len(launches.items) {return false}
			launches.items[launches.n] = i64(t.item)
			launches.n += 1
			generations[t.item] += 1
		}
		if row.record.event.op == .Complete && row.record.event.outcome == .Success {
			if deliveries.n == len(deliveries.items) {return false}
			deliveries.items[deliveries.n] = i64(t.item)
			deliveries.n += 1
		}
	}
	ok = q.check_field(diffs,"mixed launch order",w.launches,launches) && ok
	ok = q.check_field(diffs,"mixed acceptance order",w.deliveries,deliveries) && ok
	for i in 0..<2 {
		ok = q.check_field(diffs,"mixed dispatch generation",generations[i],s.current.mixed.launched[i]) && ok
		if w.done[i-JOIN] {
			d, _, bytes, valid := rs.mixed_result(s.current,u32(i))
			ok = q.check_field(diffs,"mixed accepted evidence",true,valid) && ok
			ok = q.check_field(diffs,"mixed accepted step",u32(2+i),d.key.ticket.step) && ok
			ok = q.check_field(diffs,"mixed output bytes",mixed_output(i64(i)),string(bytes)) && ok
		}
	}
	if w.joins == 1 {
		buf: [128]u8
		ordered, valid := rs.mixed_join_view(s.current,buf[:])
		ok = q.check_field(diffs,"mixed ordered join evidence",true,valid) && ok
		ok = q.check_field(diffs,"mixed ordered join",`["{\"ids\":[\"z\"]}","{\"ids\":[\"a\"]}"]`,string(ordered)) && ok
	}
	return ok
}
