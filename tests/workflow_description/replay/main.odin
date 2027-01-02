// Replay one model input through the public production package. The arguments
// are inputs only. The gate compares the printed refusal and report.
//
// usage: replay CALLER ID VERB SCOPE PATCH STRUCTURE FOUND ACTIVE SEQ DIGEST DAMAGED
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import wd "../../../odin/workflowdescription"

main :: proc() {
	if len(os.args) != 12 {os.exit(2)}
	a := os.args[1:]
	caller, id, verb, scope, patch := a[0], a[1], a[2], a[3], a[4]
	args: [dynamic]string
	defer delete(args)
	append(&args, verb, id, "--scope", scope, "--output", "json")
	if a[5] == "true" {append(&args, "--structure")}
	switch patch {
	case "good": append(&args, "--node-patch", `{"n":{"model":"m"}}`)
	case "unknown": append(&args, "--node-patch", `{"z":{}}`)
	}
	request, parsed := wd.parse(args[:], context.allocator)
	if parsed != .Ok {os.exit(3)}

	seq, seq_ok := strconv.parse_int(a[8], 10)
	digest, digest_ok := strconv.parse_int(a[9], 10)
	if !seq_ok || !digest_ok {os.exit(2)}
	text := "damaged"
	healthy := strings.concatenate({`{"format":"noko-local-v1","id":"`, id, `","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"v"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`})
	defer delete(healthy)
	if a[10] != "true" {text = healthy}
	source := make([]u8, len(text))
	defer delete(source)
	copy(source, text)

	subject := wd.Subject{
		found = a[6] == "true", current = a[6] == "true", active = a[7] == "true",
		id = id, sequence = i64(seq), source = source,
	}
	subject.digest[31] = u8(digest)
	if caller == "2" {subject.authority[0] = 1}
	rights := wd.Rights{read = true, source = caller != "1"}
	report, refusal := wd.describe(request, rights, subject, context.allocator)
	defer wd.release(&report)
	fmt.printf("refusal=%v unchanged=%v\n", refusal, string(source) == text)
	fmt.print(string(report.bytes[:]))
}
