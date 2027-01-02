package productivity_review

import files "../intentstore"

Sink_Claim :: struct {
	name, tag: Digest,
	physical: Physical,
}

@(private)
sink_leaf :: proc(name: Digest, suffix: string, out: ^Leaf) -> cstring {
	local := name
	out^ = {}
	_ = hex_encode(local[:], out[:64])
	copy(out[64:], suffix)
	return cstring(&out[0])
}

@(private)
sink_record :: proc(s: ^Store, expected: Subject, physical: Physical) -> (Sink_Claim, bool) {
	if !linked(s) || !physical_valid(physical) {return {}, false}
	subject, ok := subject_record(expected, s.validator, false)
	if !ok || subject.family != .Drive {return {}, false}
	ticket := physical
	// A second serial for this same run step cannot publish again.
	coordinate := [4]u64be{ticket.device, ticket.inode, ticket.run, u64be(ticket.step)}
	name := authenticate(&s.key, subject.family, "sink-coordinate", record_bytes(&coordinate))
	tag := authenticate(&s.key, subject.family, "sink-dispatch", name[:], record_bytes(&subject), record_bytes(&ticket))
	return {name, tag, physical}, true
}

sink_unused :: proc(s: ^Store, expected: Subject, physical: Physical) -> bool {
	record, ok := sink_record(s, expected, physical)
	if !ok {return false}
	name: Leaf
	return absent(s.dir, sink_leaf(record.name, ".sink-v1", &name)) &&
	       absent(s.dir, sink_leaf(record.name, ".sink-done-v1", &name))
}

claim_sink :: proc(s: ^Store, expected: Subject, physical: Physical) -> (Sink_Claim, bool) {
	claim, ok := sink_record(s, expected, physical)
	if !ok {return {}, false}
	name: Leaf
	if files.create_once(s.dir, sink_leaf(claim.name, ".sink-v1", &name), claim.tag[:]) != .Durable ||
	   !linked(s) {return {}, false}
	return claim, true
}

finish_sink :: proc(s: ^Store, expected: Subject, claim: Sink_Claim, count: u64, bytes: Digest) -> bool {
	record, ok := sink_record(s, expected, claim.physical)
	if !ok || record != claim || bytes == {} {return false}
	name: Leaf
	on_disk: Digest
	if !files.read(s.dir, sink_leaf(claim.name, ".sink-v1", &name), on_disk[:]) ||
	   !equal(on_disk, claim.tag) {return false}
	receipt := Receipt{state = .Applied, bytes = u64be(count), result = bytes}
	tag := authenticate(&s.key, expected.family, "sink-receipt", record.tag[:], record_bytes(&receipt))
	sealed := Receipt_Record{receipt = receipt, tag = tag}
	_ = files.publish(s.dir, sink_leaf(claim.name, ".sink-done-v1", &name), record_bytes(&sealed))
	checked: Receipt_Record
	return files.read(s.dir, sink_leaf(claim.name, ".sink-done-v1", &name), record_bytes(&checked)) &&
	       checked == sealed && linked(s)
}
