#+test
package cachecli

import "core:testing"

@(private = "file")
message_of :: proc(args: ..string) -> string {
	command, message := parse(args)
	delete(command.options)
	return message
}

@(test)
group_and_operation_help :: proc(t: ^testing.T) {
	for args in ([][]string{{}, {"-h"}, {"--help"}}) {
		command, message := parse(args)
		testing.expect(t, command.help && command.operation == .None && message == "")
	}
	command, message := parse({"put", "--output", "text", "--help"})
	defer delete(command.options)
	testing.expect(t, command.help && command.operation == .Put && message == "")
}

@(test)
last_value_and_attached_forms :: proc(t: ^testing.T) {
	command, message := parse({"get", "c", "--scope", "a", "--scope=b", "--key", "-", "--output=json"})
	defer delete(command.options)
	testing.expect_value(t, message, "")
	testing.expect_value(t, command.options["scope"], "b")
	testing.expect_value(t, command.options["key"], "-")
	testing.expect_value(t, command.id, "c")
}

@(test)
refused_forms :: proc(t: ^testing.T) {
	testing.expect(t, message_of("purge", "c") != "")
	testing.expect(t, message_of("get", "c", "--scope", "s", "--cursor", "1") != "")
	testing.expect(t, message_of("get", "c", "--scope", "s", "--key") != "")
	testing.expect(t, message_of("get", "c", "--scope", "s", "--key=") != "")
	testing.expect(t, message_of("get", "c", "--scope", "s", "--key", "k", "--keys-file", "f") != "")
	testing.expect(t, message_of("get", "c", "--key", "k") != "")
	testing.expect(t, message_of("get", "c", "d", "--scope", "s", "--key", "k") != "")
	testing.expect(t, message_of("put", "c", "--scope", "s", "--request-file", "f") != "")
	testing.expect(t, message_of("put", "c", "--scope", "s", "--entries-file", "f", "--key", "k") != "")
	testing.expect(t, message_of("keys", "c", "--scope", "s", "--key", "k") != "")
	testing.expect(t, message_of("prune", "c", "--scope", "s") != "")
	testing.expect(t, message_of("maintain", "c", "--cache-ids-file", "f") != "")
	testing.expect(t, message_of("configure", "c", "--output", "text") != "")
	testing.expect(t, message_of("configure", "x-plugin-a") != "")
	testing.expect_value(t, message_of("keys", "x-plugin-a", "--scope", "s"), "")
}

@(test)
signed_decimals :: proc(t: ^testing.T) {
	high, high_ok := number("9223372036854775807")
	testing.expect(t, high_ok && high == max(i64))
	for bad in ([]string{"", "+", "1.5", "1_0", "0x1", "9223372036854775808"}) {
		_, ok := number(bad)
		testing.expectf(t, !ok, "admitted %q", bad)
	}
}
