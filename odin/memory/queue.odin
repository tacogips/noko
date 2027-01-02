package memory

QUEUE_MAX_REQUESTS :: 1024
QUEUE_MAX_PENDING :: 256
QUEUE_MAX_VALUE :: 256 * 1024

// A zero length represents an absent value. Digests are borrowed lowercase hex.
Transaction_Value :: struct {
	slot:   int,
	length: int,
	digest: string,
}

Queue_Item :: struct {
	request: string,
	digest:  string,
	value:   Transaction_Value,
	claim:   string,
}

Queue_Action :: enum {Enqueue, Consume, Ack}
Queue_Status :: enum {Enqueued, Duplicate, Claimed, Acknowledged, Empty, Busy, Missing, Conflict, Limit}

Queue_Decision :: struct {
	status: Queue_Status,
	index:  int, // item index for a claim or ack, -1 when no existing item is selected
	change: bool,
}

// Items are in FIFO order, including tombstones. Each item can be claimed
// once, so the item bound also bounds claim identities.
queue_decide :: proc(items: []Queue_Item, action: Queue_Action, request, digest: string) -> Queue_Decision {
	front := -1
	pending := 0
	for item, i in items {
		if item.value.length != 0 {
			if front < 0 {front = i}
			pending += 1
		}
		if action == .Enqueue && item.request == request {
			return {.Duplicate if item.digest == digest else .Conflict, -1, false}
		}
		if action != .Enqueue && item.claim == request {
			return {.Claimed if action == .Consume && item.value.length != 0 else .Acknowledged,
			        i, action == .Ack && item.value.length != 0}
		}
	}
	switch action {
	case .Enqueue:
		if len(items) >= QUEUE_MAX_REQUESTS || pending >= QUEUE_MAX_PENDING {return {.Limit, -1, false}}
		return {.Enqueued, -1, true}
	case .Ack: return {.Missing, -1, false}
	case .Consume:
		if front < 0 {return {.Empty, -1, false}}
		if items[front].claim != "" {return {.Busy, -1, false}}
		return {.Claimed, front, true}
	}
	return {.Conflict, -1, false}
}
