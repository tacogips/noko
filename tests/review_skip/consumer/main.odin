package main

// External consumer of the public Pause and Skip surface.

import rhost "../../../odin/runhost"
import rs "../../../odin/runstate"

main :: proc() {
	req := rhost.Review_Request{action = .Skip, head = {0 = 1}, resume = true}
	result: rhost.Review_Result
	result.outcome = rhost.Review_Action_Outcome.Skipped
	command := rs.Review_Command{event = {op = .Skip, claim = 1}}
	_, _, _ = req, result, command
}
