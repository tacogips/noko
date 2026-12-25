"""The `plugin` dispatch guards of odin/cmd/noko/main.odin, read as text.

Three owners share the word `plugin`: acquisition and execution, owner policy
and the registry lifecycle. Their word sets are disjoint, so exactly these
guards test it, side by side and in this order, each calling its own owner.
"""

GUARDS = (
    ('if len(args) >= 3 && args[1] == "plugin" && plugin_exec_word(args[2]) {',
     "os.exit(plugin_exec_main(args[2:]))"),
    ('if len(args) >= 3 && args[1] == "plugin" && (args[2] == "config-dir" || args[2] == "config") {',
     "os.exit(plugincli.process_main(args[2:]))"),
    ('if len(args) >= 3 && args[1] == "plugin" &&',
     "os.exit(pluginlocal.process_main(args[2:]))"),
)


def dispatch_fault(source):
    """The first broken dispatch rule, or None."""
    lines = [line.strip() for line in source.splitlines()]
    guards = [(number, line) for number, line in enumerate(lines) if line.startswith("if ")]
    family = [index for index, (_, line) in enumerate(guards) if 'args[1] == "plugin"' in line]
    found = [guards[index][1] for index in family]
    if found != [guard for guard, _ in GUARDS]:
        return f"exact plugin guards {found}"
    if family != list(range(family[0], family[0] + len(GUARDS))):
        return "the plugin family is split"
    for index, (guard, call) in zip(family, GUARDS):
        number = guards[index][0]
        exits = next((line for line in lines[number + 1:] if line.startswith("os.exit(")), None)
        if exits != call:
            return f"{guard} calls {exits}, want {call}"
    return None
