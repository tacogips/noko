#+build darwin
package main

import auth "../../connectors/auth"
import review "../../connectors/productivityreview"
import office "../../connectors/googledocs"
import rh "../../runhost"

// Do not open workflow inputs or a review for a sign-in that cannot issue a
// usable lease. Renewal availability and the login come from one record.
@(private)
saved_google_account_inspect :: proc(store: ^auth.Store, account: string, now: i64) -> (auth.Summary, auth.Status) {
	summary, renewable, status := auth.google_account_inspect(store, account)
	if status != .Ok {return {}, status}
	if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN ||
	   !renewable && summary.expires_at <= now + auth.EXPIRY_MARGIN {
		auth.summary_destroy(&summary)
		return {}, .Login_Required
	}
	return summary, .Ok
}

@(private)
office_review_subject :: proc(subject: review.Subject) -> review.Status_Subject {
	return {subject.family, subject.operation, subject.principal}
}

// Only a fresh inspection admits a launch. Reopen authenticates the saved
// request commitment without consulting files that belonged to the attempt.
@(private)
office_review_inspect :: proc(store: ^review.Store, id: review.ID, confirmation: review.Digest,
                              subject: ^review.Subject, fresh: bool, now: i64) -> (review.Approval, bool) {
	approval: review.Approval
	valid: bool
	if fresh {
		approval, valid = review.inspect(store, id, subject^, true, now)
	} else {
		request: review.Digest
		approval, request, valid = review.inspect_reopen(store, id, office_review_subject(subject^),
		                                                  subject.binding, subject.preview, now)
		subject.request = request
	}
	return approval, valid && approval.id == id && approval.commitment != {} &&
	       review.equal(confirmation, approval.confirmation)
}

@(private)
office_review_physical :: proc(dispatch: rh.Native_Connector_Dispatch) -> review.Physical {
	ticket := dispatch.ticket
	return {policy = review.Digest(dispatch.policy), device = u64be(dispatch.device), inode = u64be(dispatch.inode),
	        run = u64be(ticket.run_id), step = u32be(ticket.step), serial = u32be(ticket.serial),
	        wave = u32be(ticket.wave), item = u32be(ticket.item)}
}

@(private)
office_review_receipt :: proc(outcome: office.Outcome, result: []u8, capacity: int) -> review.Receipt {
	switch outcome.effect {
	case .Not_Sent: return {state = .Not_Sent}
	case .Rejected: return {state = .Rejected}
	case .Accepted_Unread: return {state = .Accepted_Unread}
	case .Applied:
		if outcome.status == .Ok && len(result) > 0 && len(result) <= capacity {
			return {state = .Applied, bytes = u64be(len(result)), result = review.digest(result)}
		}
		return {state = .Accepted_Unread}
	case .Unknown, .None: return {state = .Unknown}
	}
	return {state = .Unknown}
}
