package flowrun

// The plan, the scheduler and their pure decisions live in odin/flowcore. These
// aliases keep this package's public names on that one implementation, and the
// constants below are the ones only the runner and its hosts need.

import "../flowcore"
import pm "../profilemodels"

MAX_STREAM_BYTES    :: 1_048_576
MAX_EVENTS          :: 4096
DEFAULT_DEADLINE_MS :: 300_000
MAX_PATH_BYTES      :: 4096
MAX_WORKDIR_BYTES   :: 1023
MAX_HOME_BYTES      :: 4096
MAX_MODEL_BYTES     :: pm.MAX_BYTES
POLL_MS             :: 20

HELP_TEXT :: "usage: noko workflow run [--max-steps N] [--deadline-ms N] [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE\n"

// flowcore/types.odin
MAX_NODES        :: flowcore.MAX_NODES
MAX_STEPS        :: flowcore.MAX_STEPS
MAX_TRANSITIONS  :: flowcore.MAX_TRANSITIONS
MAX_BUDGET       :: flowcore.MAX_BUDGET
MAX_ITEMS        :: flowcore.MAX_ITEMS
MAX_CONCURRENCY  :: flowcore.MAX_CONCURRENCY
MAX_TEXT_BYTES   :: flowcore.MAX_TEXT_BYTES
MAX_JOINED_BYTES :: flowcore.MAX_JOINED_BYTES
MAX_INPUT_BYTES  :: flowcore.MAX_INPUT_BYTES
MAX_DEADLINE_MS  :: flowcore.MAX_DEADLINE_MS
FORMAT           :: flowcore.FORMAT
Code             :: flowcore.Code
code_text        :: flowcore.code_text
exit_code        :: flowcore.exit_code

// flowcore/plan.odin
Span                :: flowcore.Span
Node_Kind           :: flowcore.Node_Kind
Succ_Kind           :: flowcore.Succ_Kind
Role                :: flowcore.Role
Node                :: flowcore.Node
Step                :: flowcore.Step
Plan                :: flowcore.Plan
Route_Kind          :: flowcore.Route_Kind
Route               :: flowcore.Route
plan_text           :: flowcore.plan_text
plan_step_id        :: flowcore.plan_step_id
plan_node_id        :: flowcore.plan_node_id
plan_node_kind      :: flowcore.plan_node_kind
plan_repeatable     :: flowcore.plan_repeatable
plan_step_access    :: flowcore.plan_step_access
plan_lock_access    :: flowcore.plan_lock_access
plan_literal        :: flowcore.plan_literal
plan_item           :: flowcore.plan_item
plan_route          :: flowcore.plan_route
text_valid          :: flowcore.text_valid
text_ok             :: flowcore.text_ok
plan_compile        :: flowcore.plan_compile
plan_compile_seeded :: flowcore.plan_compile_seeded
plan_release        :: flowcore.plan_release

// flowcore/kinds.odin
Repeat_Rule      :: flowcore.Repeat_Rule
Kind_Traits      :: flowcore.Kind_Traits
MAX_RESULT_BYTES :: flowcore.MAX_RESULT_BYTES
kind_traits      :: flowcore.kind_traits
result_limit     :: flowcore.result_limit
result_valid     :: flowcore.result_valid
plan_versioned   :: flowcore.plan_versioned

// flowcore/machine.odin
Phase                :: flowcore.Phase
Term                 :: flowcore.Term
Item                 :: flowcore.Item
Ticket               :: flowcore.Ticket
Wave                 :: flowcore.Wave
Sched                :: flowcore.Sched
sched_init           :: flowcore.sched_init
sched_terminal       :: flowcore.sched_terminal
sched_is_live        :: flowcore.sched_is_live
sched_issue          :: flowcore.sched_issue
sched_settle_success :: flowcore.sched_settle_success
sched_settle_fail    :: flowcore.sched_settle_fail
sched_stop           :: flowcore.sched_stop
term_code            :: flowcore.term_code
remaining_ms         :: flowcore.remaining_ms

// flowcore/dynamic.odin
MAX_DYNAMIC_ITEMS   :: flowcore.MAX_DYNAMIC_ITEMS
MAX_ITEMS_SOURCE    :: flowcore.MAX_ITEMS_SOURCE
Items_Refusal       :: flowcore.Items_Refusal
items_failure       :: flowcore.items_failure
items_failure_known :: flowcore.items_failure_known
dependency_failure_known :: flowcore.dependency_failure_known
escaped_size        :: flowcore.escaped_size
items_find          :: flowcore.items_find
items_decode        :: flowcore.items_decode
plan_dynamic        :: flowcore.plan_dynamic
plan_dynamic_source :: flowcore.plan_dynamic_source
plan_dynamic_worker :: flowcore.plan_dynamic_worker
plan_items_from     :: flowcore.plan_items_from
Failure_Policy      :: flowcore.Failure_Policy

// flowcore/dynamic_sched.odin
sched_open_dynamic :: flowcore.sched_open_dynamic

// flowcore/call_input.odin
MAX_CALL_PARAMETERS :: flowcore.MAX_CALL_PARAMETERS
Call_Refusal        :: flowcore.Call_Refusal
Call_Row            :: flowcore.Call_Row
call_object         :: flowcore.call_object

// flowcore/question.odin
MAX_QUESTION_PROMPT_BYTES :: flowcore.MAX_QUESTION_PROMPT_BYTES
MAX_QUESTION_ITEM_DIGITS  :: flowcore.MAX_QUESTION_ITEM_DIGITS
plan_compile_durable      :: flowcore.plan_compile_durable
plan_question             :: flowcore.plan_question
plan_question_applies     :: flowcore.plan_question_applies

// flowcore/review.odin
Review_Role          :: flowcore.Review_Role
Review_Verdict       :: flowcore.Review_Verdict
Review_Gate          :: flowcore.Review_Gate
review_bind          :: flowcore.review_bind
review_issue         :: flowcore.review_issue
review_settle        :: flowcore.review_settle
review_fail          :: flowcore.review_fail
review_retry_allowed :: flowcore.review_retry_allowed
review_restart       :: flowcore.review_restart

// flowcore/review_wire.odin
Review_Identity       :: flowcore.Review_Identity
REVIEW_HEADER_BYTES   :: flowcore.REVIEW_HEADER_BYTES
REVIEW_REQUEST_BYTES  :: flowcore.REVIEW_REQUEST_BYTES
REVIEW_REPLY_BYTES    :: flowcore.REVIEW_REPLY_BYTES
review_encode_request :: flowcore.review_encode_request
review_decode_reply   :: flowcore.review_decode_reply

// flowcore/window.odin
WINDOW_MAX_ITEMS        :: flowcore.WINDOW_MAX_ITEMS
WINDOW_MAX_RESULT_BYTES :: flowcore.WINDOW_MAX_RESULT_BYTES
Window_Phase            :: flowcore.Window_Phase
Window_Stop             :: flowcore.Window_Stop
Window_Slot             :: flowcore.Window_Slot
Window                  :: flowcore.Window
window_room             :: flowcore.window_room
Window_Open             :: flowcore.Window_Open
window_open             :: flowcore.window_open
Window_Issue            :: flowcore.Window_Issue
window_issue            :: flowcore.window_issue
Window_Start            :: flowcore.Window_Start
window_start            :: flowcore.window_start
window_stop             :: flowcore.window_stop
window_start_refused    :: flowcore.window_start_refused
Window_Settle           :: flowcore.Window_Settle
window_settle           :: flowcore.window_settle
window_committed        :: flowcore.window_committed
window_join_ready       :: flowcore.window_join_ready
Window_Join             :: flowcore.Window_Join
window_claim_join       :: flowcore.window_claim_join
window_close            :: flowcore.window_close
window_drained          :: flowcore.window_drained
window_invariant        :: flowcore.window_invariant

// flowcore/window_view.odin
Window_Read         :: flowcore.Window_Read
Window_Shape        :: flowcore.Window_Shape
Window_View         :: flowcore.Window_View
window_view_make    :: flowcore.window_view_make
window_view_sources :: flowcore.window_view_sources
window_view_total   :: flowcore.window_view_total
window_view_shape   :: flowcore.window_view_shape
window_view_source  :: flowcore.window_view_source
window_view_item    :: flowcore.window_view_item

// flowcore/window_set.odin
Window_Row :: flowcore.Window_Row
Window_Set :: flowcore.Window_Set

// flowcore/join.odin
join_array :: flowcore.join_array
hex_digit  :: flowcore.hex_digit
