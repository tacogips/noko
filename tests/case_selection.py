"""Which cases a case runner runs, and that it completed exactly those.

Shared by the Notion, S3 and Apple runners. A selection is refused before any
fixture exists. self_test holds the controls and every runner calls it."""


class Refused(Exception):
    """A mode or selection that would run something else than what was asked."""


INCOMPLETE = "selection"  # the key of a run that did not complete its selection


def select(cases, names=None):
    """None is every case. An explicit selection is nonempty, unique and known."""
    if names is None:
        return list(cases)
    if not names:
        raise Refused("an empty selection")
    known = {case.__name__ for case in cases}
    twice = sorted({name for name in names if names.count(name) > 1})
    unknown = sorted(set(names) - known)
    if twice or unknown:
        raise Refused(f"selected twice {twice}, unknown {unknown}")
    return [case for case in cases if case.__name__ in names]


def command(argv, cases, modes):
    """argv is a mode, the driver, noko, a directory and case names. modes maps
    each mode to whether it must name its cases."""
    if len(argv) < 4 or argv[0] not in modes:
        raise Refused(f"a mode of {sorted(modes)}, a driver, noko and a directory are needed")
    mode, driver, noko, directory, *names = argv
    chosen = select(cases, names if names or modes[mode] else None)
    return driver, noko, directory, names or None, chosen


def completion(chosen, finished):
    """Nothing when the finished names are the selected ones, each once."""
    wanted = sorted(case.__name__ for case in chosen)
    if sorted(finished) == wanted:
        return {}
    return {INCOMPLETE: f"selected {wanted}, completed {sorted(finished)}"}


def verdict(chosen, failed):
    """Prints the summary of a complete run and returns the exit status."""
    if INCOMPLETE in failed:
        return 1
    print(f"{len(chosen) - len(failed)} of {len(chosen)} cases passed")
    return 1 if failed else 0


# A full run may name cases, a case run must.
MODES = {"run": False, "case": True}


def runner_control(parse, first, second):
    """A runner's own argv parser over its own cases. The two named cases are each
    selected and completed once, a full run stays full and every other form is
    refused before anything exists."""
    head = ["driver", "noko", "dir"]
    chosen = parse(["case", *head, second, first])[4]
    if sorted(case.__name__ for case in chosen) != sorted((first, second)) or completion(chosen, [first, second]):
        raise AssertionError(f"selection control: case mode did not select {first} and {second}")
    if parse(["run", *head])[3] is not None:
        raise AssertionError("selection control: a full run was narrowed")
    for argv in (["case", *head], ["case", *head, first, first], ["case", *head, "no_such_case"],
                 ["case", *head, first, "no_such_case"], ["walk", *head, first], ["run", *head, "no_such_case"]):
        try:
            parse(argv)
        except Refused:
            continue
        raise AssertionError(f"selection control accepted {argv}")


def self_test():
    def first():
        pass

    def second():
        pass

    cases = [first, second]

    def refused(call, *args):
        try:
            call(*args)
        except Refused:
            return
        raise AssertionError(f"selection control accepted {args}")

    def holds(ok, what):
        if not ok:
            raise AssertionError("selection control: " + what)

    for names in (["third"], ["first", "third"], ["first", "first"], []):
        refused(select, cases, names)
    modes = {"run": False, "case": True}
    for argv in (["walk", "d", "n", "dir"], ["run", "d", "n"], ["case", "d", "n", "dir"], ["run", "d", "n", "dir", "third"]):
        refused(command, argv, cases, modes)
    holds(command(["run", "d", "n", "dir"], cases, modes)[3:] == (None, cases), "a full run")
    holds(command(["case", "d", "n", "dir", "second", "first"], cases, modes)[4] == cases, "a valid pair")
    holds(completion(cases, ["second", "first"]) == {}, "a complete pair was refused")
    for finished in ([], ["first"], ["first", "first"], ["first", "second", "second"]):
        missed = completion(cases, finished)
        holds(bool(missed) and verdict(cases, missed) == 1, f"completing {finished} passed")
