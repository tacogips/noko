"""What a mutation control may credit. A case labels the assertion that tells a
seeded defect with a fixed reason, and a control passes only when every case it
names failed by exactly that one assertion and nothing else failed. A timeout,
another assertion, a leak, a failed cleanup and an extra case or cause are not
detections. Shared by the Notion and S3 runners; self_test holds the controls
and every runner calls it."""
from contextlib import contextmanager


@contextmanager
def intended(reason, kind=AssertionError, when=lambda error: True):
    """An assertion of `kind` raised in the block is the failure `reason`, when
    `when` confirms the effect of the defect. The block holds the check only,
    never the command that leads up to it, so that a failed setup, a timeout or
    a crash stays unlabelled. None labels nothing."""
    try:
        yield
    except kind as error:
        if reason and when(error):
            error.reason = reason
        raise


def refuse(reason, observed, what):
    """Fails with the label `reason` when the effect of the defect was observed.
    A check that merely did not get what it wanted is not such an observation and
    stays with the ordinary, unlabelled assertions that follow. None labels nothing."""
    if reason and observed:
        error = AssertionError(what)
        error.reason = reason
        raise error


def reason_of(error):
    """The label of a failure, or None. A failure whose cleanup failed too is no
    plain detection."""
    if getattr(error, "cleanup_failed", False):
        return None
    return getattr(error, "reason", None)


class Report(str):
    """A case's failure text with one cause per separate thing that failed."""

    def __new__(cls, text, causes):
        report = super().__new__(cls, text)
        report.causes = tuple(causes)
        return report


def causes(failed):
    """{case: causes} of a run. A plain text, like the selection check, has no label."""
    return {name: getattr(report, "causes", (None,)) for name, report in failed.items()}


def detected(expected, failed):
    """True only when the failed cases are those of expected, each for its own
    reason and nothing else."""
    return causes(failed) == {name: (reason,) for name, reason in expected.items()}


def self_test():
    def report(*labels):
        return Report("text", labels)

    expected = {"a": "lost", "b": "seen"}
    exact = {"a": report("lost"), "b": report("seen")}
    refused = (
        {}, {"a": report("lost")}, {**exact, "c": report("lost")},
        {**exact, "b": report("lost")}, {**exact, "b": report(None)},
        {**exact, "b": report("seen", None)}, {**exact, "b": report(None, "seen")},
        {**exact, "selection": "selected ['a'], completed []"},
    )
    if not detected(expected, exact):
        raise AssertionError("reason control: the intended set was refused")
    for failed in refused:
        if detected(expected, failed):
            raise AssertionError(f"reason control: accepted {causes(failed)}")

    def labelled(block, reason="lost", **options):
        try:
            with intended(reason, **options):
                block()
        except BaseException as error:
            return reason_of(error)
        raise AssertionError("reason control: the block passed")

    def fails():
        raise AssertionError("a check")

    def times_out():
        raise TimeoutError("late")

    def cleanup():
        error = AssertionError("a check")
        error.cleanup_failed = True
        raise error

    got = (labelled(fails), labelled(fails, None), labelled(times_out), labelled(cleanup),
           labelled(fails, when=lambda error: False))
    if got != ("lost", None, None, None, None):
        raise AssertionError(f"reason control: labels {got}")

    def refused(reason, observed):
        try:
            refuse(reason, observed, "seen")
        except AssertionError as error:
            return reason_of(error)
        return "passed"

    got = (refused("lost", True), refused("lost", False), refused(None, True))
    if got != ("lost", "passed", "passed"):
        raise AssertionError(f"reason control: observations {got}")
