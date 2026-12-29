#+test
package memory

import "core:testing"

@(test)
queue_bounds_allow_duplicates_and_keep_old_claims :: proc(t: ^testing.T) {
	pending: [QUEUE_MAX_PENDING]Queue_Item
	for &item in pending {item.value.length = 1}
	pending[0].request, pending[0].digest = "initial", "same"
	testing.expect_value(t, queue_decide(pending[:], .Enqueue, "additional", "new").status, Queue_Status.Limit)
	testing.expect_value(t, queue_decide(pending[:], .Enqueue, "initial", "same").status, Queue_Status.Duplicate)
	testing.expect_value(t, queue_decide(pending[:], .Enqueue, "initial", "changed").status, Queue_Status.Conflict)
	testing.expect_value(t, queue_decide(pending[:QUEUE_MAX_PENDING-1], .Enqueue, "additional", "new").status, Queue_Status.Enqueued)

	acknowledged: [QUEUE_MAX_REQUESTS]Queue_Item
	acknowledged[0].request, acknowledged[0].digest, acknowledged[0].claim = "original", "same", "claim"
	testing.expect_value(t, queue_decide(acknowledged[:], .Enqueue, "new", "new").status, Queue_Status.Limit)
	testing.expect_value(t, queue_decide(acknowledged[:QUEUE_MAX_REQUESTS-1], .Enqueue, "new", "new").status, Queue_Status.Enqueued)
	testing.expect_value(t, queue_decide(acknowledged[:], .Consume, "claim", "").status, Queue_Status.Acknowledged)
	testing.expect_value(t, queue_decide(acknowledged[:], .Consume, "fresh", "").status, Queue_Status.Empty)
}
