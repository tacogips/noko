#+build darwin
package statestephost

import statestep ".."
import memory "../../memory"
import "core:strings"

QUEUE_SLOTS :: memory.QUEUE_MAX_PENDING + 1

@(private)
queue_manifest_ok :: proc(items: []memory.Queue_Item) -> bool {
	if len(items) > memory.QUEUE_MAX_REQUESTS {return false}
	used: [QUEUE_SLOTS]bool
	pending := 0
	for item, i in items {
		if !statestep.lower_hex(item.request, 64) || !statestep.lower_hex(item.digest, 64) {return false}
		if item.claim != "" && !statestep.lower_hex(item.claim, 64) {return false}
		for prior in items[:i] {
			if prior.request == item.request || (item.claim != "" && prior.claim == item.claim) {return false}
		}
		if item.value.length == 0 {
			// Acknowledged items form a prefix of the queue.
			if pending != 0 || item.claim == "" || item.value != {} {return false}
			continue
		}
		if !tx_value_valid(item.value, QUEUE_SLOTS, memory.QUEUE_MAX_VALUE) || item.value.digest != item.digest ||
		   used[item.value.slot] || (pending != 0 && item.claim != "") {return false}
		used[item.value.slot] = true
		pending += 1
	}
	return pending <= memory.QUEUE_MAX_PENDING
}

@(private)
tx_queue :: proc(t: ^Transaction) -> End {
	w := t.w
	action := memory.Queue_Action.Enqueue
	domain := "enqueue-request"
	switch w.tx.action {
	case "consume": action, domain = .Consume, "claim-request"
	case "ack": action, domain = .Ack, "claim-request"
	}
	request := tx_tuple(w, {domain, tx_arg(w, "requestId").text})
	digest := tx_hash(w, w.tx.data) if action == .Enqueue else ""
	items := t.current.queue
	decision := memory.queue_decide(items, action, request, digest)
	if decision.status == .Conflict {return failed(.Conflict)}
	if decision.status == .Limit {return failed(.Limit)}
	status: string
	data: string
	switch decision.status {
	case .Enqueued: status = "enqueued"
	case .Duplicate: status = "duplicate"
	case .Acknowledged: status = "acknowledged"
	case .Empty: status = "empty"
	case .Busy: status = "busy"
	case .Missing: status = "missing"
	case .Claimed:
		status = "claimed"
		value := items[decision.index].value
		if value.length > w.r.limit {return failed(.Limit)}
		end: End
		ok: bool
		data, end, ok = tx_read_value(t, value)
		if !ok {return end}
	case .Conflict: return failed(.Conflict)
	case .Limit: return failed(.Limit)
	}
	b := strings.builder_make(w.a)
	put(&b, `{"when":{"always":true},"payload":{"status":`)
	put_quoted(&b, status)
	if data != "" {put(&b, `,"value":`, data)}
	put(&b, "}}")
	text := strings.to_string(b)
	if data != "" && len(text) > w.r.limit {return failed(.Limit)}
	if !decision.change {return done(text)}
	count := len(items) + (1 if action == .Enqueue else 0)
	next, err := make([]memory.Queue_Item, count, w.a)
	if err != nil {return NO_MEMORY}
	copy(next, items)
	t.next.queue = next
	switch action {
	case .Enqueue:
		used: [QUEUE_SLOTS]bool
		for item in items {
			if item.value.length != 0 {used[item.value.slot] = true}
		}
		for taken, slot in used {
			if taken {continue}
			t.spare = {slot, len(w.tx.data), digest}
			next[len(items)] = {request, digest, t.spare, ""}
			break
		}
	case .Consume: next[decision.index].claim = request
	case .Ack: next[decision.index].value = {}
	}
	return done(text)
}
