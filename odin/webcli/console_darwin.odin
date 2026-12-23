#+build darwin
package webcli

// The journal read behind console run grants. It lives with the composition so
// that the web host depends on no run store.

import st "../runstore"
import wr "../webreads"

// One confirmed read of an ordinary journal.
@(private)
read_receipt :: proc(root: i32, number: u64) -> (receipt: wr.Receipt, ok: bool) {
	header, summary, status := st.committed(root, number)
	if status.reason != .None || header.monitored || header.identity.run_id != number {return {}, false}
	receipt.run = number
	receipt.definition, receipt.policy = header.identity.definition, header.identity.policy
	receipt.revision, receipt.digest = summary.revision, summary.digest
	#partial switch summary.terminal.cause {
	case .None: receipt.status = .Pending
	case .Succeeded: receipt.status = .Succeeded
	case: receipt.status = .Failed
	}
	return receipt, true
}
