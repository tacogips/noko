package negative

import tp "../../../odin/topics"

// A request identifier is not a MainBot identity.
main :: proc() {
	request := tp.Request_ID(1)
	bot: tp.MainBot_ID = request
	_ = bot
}
