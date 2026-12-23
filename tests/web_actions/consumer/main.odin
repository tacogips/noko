package main

// The public importing surface of odin/webactions: route, body and one run.

import wa "../../../odin/webactions"

require :: proc(condition: bool, what: string) {
	if !condition {panic(what)}
}

main :: proc() {
	route, matched := wa.match_path("api/v1/instances/a/runs")
	require(matched && route.op == .Run, "route")
	body := `{"generation":"2"}`
	request, why := wa.parse(route, transmute([]u8)body)
	require(why == .None && wa.name_string(&request.identity) == "a" && request.generation == 2, "body")

	target: wa.Target
	receipt: wa.Receipt
	commands := [?]wa.Command {
		{kind = .Create, plan = 1},
		{kind = .Start, generation = 1},
		{kind = .Run, generation = request.generation, session = 9},
	}
	for command in commands {
		target, receipt = wa.commit(target, wa.decide(target, command, true), true)
	}
	out: [wa.REPLY_BYTES]u8
	status, reply := wa.render(out[:], wa.name_string(&request.identity), receipt)
	require(status == 202 && reply == `{"identity":"a","generation":"3","state":"running","sessionId":"9"}`, "reply")
	settled, applied := wa.settle(target, 9, false)
	require(applied && settled.phase == .Open && wa.version_fits(settled.generation, 1), "settle")
}
