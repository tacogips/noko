#+build darwin
// The Topics screen of the Noko app: the topics, the working agents, the board
// tasks by lane and the finished agent tasks of the selected topic, with a
// confirmed cancel and pause and resume. docs/migration/noko-app-topics.md.
package topics_screen

import "core:hash"

import "./disclosure"
import appshell "../../appshell"
import delegate "../../delegate"
import tp "../../topics"
import wb "../../workboard"

MAX_TOPIC_ROWS :: 256
MAX_AGENTS :: 512
MAX_TITLE :: 240 // bytes of a board title kept, cut at a character
MUTANT :: #config(TOPICS_SCREEN_MUTANT, "") // test only

@(private)
ID :: "topics"

VERB_CANCEL :: u8(1) // key of an agent task
VERB_PAUSE :: u8(2) // key of a topic
VERB_RESUME :: u8(3) // key of a topic

Act_Code :: enum u8 {
	Done,
	Requested,
	Gone,
	Busy,
	Refused,
	Not_Due,
	Failed,
	// The change was made and a folder of the store could not be closed after it.
	Done_Unclosed,
	Requested_Unclosed,
}

// Working, then the lanes in workboard.Status order, then Finished.
Group :: enum u8 {
	Working,
	Proposed,
	Backlog,
	Todo,
	In_Progress,
	Waiting_User,
	Pending_Review,
	Approved_For_Merge,
	Verifying_Integration,
	Blocked,
	Done,
	Cancelled,
	Finished,
}

Line_Kind :: enum u8 {
	Header,
	Task,
	Agent,
}

// value: Header: the number of lines in the group. Task: an index of
// Data.tasks. Agent: an index of Data.agents.
Line :: struct {
	kind:  Line_Kind,
	group: Group,
	value: i32,
}

Topic_Row :: struct {
	id:      string, // "topic:side"
	title:   string,
	key:     u64, // 0: cannot be selected
	listed:  bool, // in the topic store, so it can be paused
	revision: tp.Revision,
	directory: disclosure.Identity,
	policy: disclosure.File,
	life:    tp.Lifecycle, // only when listed
	pinned:  bool,
	open:    int, // board tasks of kind Task not Done or Cancelled
	working: int,
	lines:   []Line,
}

Task_Row :: struct {
	id:     u64, // workboard.Task_ID, also the key
	public: string, // what `noko board` accepts; "" when unregistered
	title:  string,
	topic:  i32, // index of Data.topics, -1 when not shown
	kind:   wb.Kind,
	status: wb.Status,
}

Agent_Row :: struct {
	drone: disclosure.Drone,
	id:          string,
	key:         u64, // 0: cannot be selected
	topic:       i32,
	agent:       delegate.Agent,
	state:       delegate.State,
	lost:        bool,
	cancelling:  bool,
	reason:      string,
	working_dir: string,
	elapsed_ms:  i64,
}

Part :: enum u8 {
	Topics,
	Board,
	Agents,
}

// Everything in a Data lives in the arena of its snapshot.
Data :: struct {
	profile: disclosure.Profile,
	detail: Detail,
	work:         Work_View,
	topics:       []Topic_Row,
	total_topics: int, // before the cap
	tasks:        []Task_Row,
	agents:       []Agent_Row, // newest first
	working:      []i32, // indexes of agents that work, newest first
	// The newest working agents that the status menu can show, at most one menu.
	menu:         [appshell.MAX_MENU_ROWS]i32, // indexes of agents
	menu_n:       int,
	more_agents:  bool,
	open:         int, // over all kept tasks
	loading:      bool, // a part was never read and has no problem yet
	// The parts that were read at least once. A count or an absence that rests on
	// another part is not known.
	known:        bit_set[Part],
	problems:     [Part]string, // "" when the part is current
}

SCREEN :: appshell.Screen {
	title = "Topics",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		act        = source_act,
		close      = source_close,
		visible_ms = 1000,
		hidden_ms  = 5000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	event = screen_event,
	refresh = detail_refresh,
	menu = screen_menu,
}

working :: proc "contextless" (a: ^Agent_Row) -> bool {
	return !delegate.terminal(a.state) && !a.lost
}

can_cancel :: proc "contextless" (a: ^Agent_Row) -> bool {
	return working(a) && !a.cancelling && a.key != 0
}

// The low 56 bits of FNV-1a, with 0 replaced by 1.
key_of :: proc(text: string) -> u64 {
	key := hash.fnv64a(transmute([]u8)text) & appshell.MAX_TARGET_KEY
	return key if key != 0 else 1
}
