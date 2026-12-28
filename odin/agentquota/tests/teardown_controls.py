"""Deterministic controls for the race fixture's teardown observation."""
from collections import deque
from errno import EACCES, EINVAL, EPERM, ESRCH

from races import require_teardown


class Script:
    def __init__(self, events):
        self.events = deque(events)
        self.now = 0

    def take(self, kind):
        assert self.events, f"unexpected {kind} after end of script"
        expected, *args = self.events.popleft()
        assert kind == expected, (kind, expected)
        return args

    def probe(self, kind, pid, signal):
        assert (pid, signal) == (42, 0), (pid, signal)
        error, *elapsed = self.take(kind)
        if elapsed:
            self.now += elapsed[0]
        if error is not None:
            raise OSError(error, "scripted probe")

    def kill(self, pid, signal):
        self.probe("leader", pid, signal)

    def killpg(self, pid, signal):
        self.probe("group", pid, signal)

    def monotonic_ns(self):
        return self.now

    def sleep(self, seconds):
        wait, = self.take("sleep")
        assert seconds == wait / 1_000_000_000, (seconds, wait)
        self.now += wait


def control(name, events, *, mode="pipe", launch="42", pre_launch=0, failure=None):
    script = Script(events)
    actual = None
    try:
        require_teardown(mode, launch, pre_launch, kill=script.kill, killpg=script.killpg,
                         monotonic_ns=script.monotonic_ns, sleep=script.sleep)
    except (ValueError, OSError) as error:
        reason = error.errno if isinstance(error, OSError) and error.errno is not None else str(error)
        actual = (type(error), reason)
    assert actual == failure, (name, actual, failure)
    assert not script.events, f"{name}: {len(script.events)} events left unobserved"
    print(f"{name} ok")


def main():
    leader_absent = ("leader", ESRCH)
    group_absent = ("group", ESRCH)
    present = ("group", None)
    ambiguous = ("group", EPERM)
    wait = ("sleep", 2_000_000)

    def expired(last):
        return TimeoutError, f"pipe: PGID 42: teardown deadline expired ({last})"

    control("pipe immediate absence", [leader_absent, group_absent])
    control("non-pipe immediate absence", [group_absent], mode="fragment")
    control("transient EPERM", [leader_absent, ambiguous, wait, group_absent])
    control("transient presence", [leader_absent, present, wait, group_absent])
    control("persistent presence", [leader_absent] + [present, wait] * 1000,
            failure=expired("present"))
    control("persistent EPERM", [leader_absent] + [ambiguous, wait] * 1000,
            failure=expired("EPERM"))
    control("alternating pending", [leader_absent] + [present, wait, ambiguous, wait] * 500,
            failure=expired("EPERM"))
    control("watchdog cap", [leader_absent, present, wait, present, wait, present, ("sleep", 1_000_000)],
            pre_launch=-11_995_000_000, failure=expired("present"))
    control("expired before probing", [], pre_launch=-12_000_000_000,
            failure=expired("no group probe"))
    control("deadline reached during leader probe", [("leader", ESRCH, 2_000_000_000)],
            failure=expired("no group probe"))
    control("ESRCH just before deadline", [leader_absent, ("group", ESRCH, 1_999_999_999)])
    control("ESRCH at deadline", [leader_absent, ("group", ESRCH, 2_000_000_000)],
            failure=expired("ESRCH"))
    control("late ESRCH", [leader_absent, ("group", ESRCH, 2_000_000_001)],
            failure=expired("ESRCH"))
    control("live leader", [("leader", None)],
            failure=(ValueError, "pipe: leader PID 42 still present"))
    control("ambiguous leader", [("leader", EPERM)], failure=(PermissionError, EPERM))
    control("non-pipe presence", [present], mode="fragment",
            failure=(ValueError, "fragment: PGID 42 still present"))
    control("non-pipe EPERM", [ambiguous], mode="fragment", failure=(PermissionError, EPERM))
    control("group EACCES", [leader_absent, ("group", EACCES)], failure=(PermissionError, EACCES))
    control("group EINVAL", [leader_absent, ("group", EINVAL)], failure=(OSError, EINVAL))
    for launch in ("", "0", "1", "-42", "+42", " 42", "4_2", "4.2", "４２", "2147483648"):
        control(f"invalid launch {launch!r}", [], launch=launch,
                failure=(ValueError, f"pipe: invalid launch PID {launch!r}"))


if __name__ == "__main__":
    main()
