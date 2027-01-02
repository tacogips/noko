"""Probe subscription query discovery through a shipped Darwin CLI, offline."""

import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile


FIXTURES = Path(__file__).with_name("fixtures")
HEADING = b"Subscription queries:\n"
QUERY_ID = b"noko.ai.subscription-usage"
HELP_ID = re.compile(rb"^  (noko\.\S+)  ", re.MULTILINE)
FAMILY_COUNTS = {"wrike": 12, "resend": 16, "google-document-ocr": 8}
LEAF = ("ai", "subscription-usage")
NO_EFFECTS = "(version 1) (allow default) (deny network*) (deny process-fork)"
STDIN_SENTINEL = b"stdin must remain unread"
GRANT_SENTINEL = b"grant must remain unread"


@contextmanager
def pipe():
    reader, writer = os.pipe()
    try:
        yield reader, writer
    finally:
        os.close(reader)
        os.close(writer)


def fixture(name):
    data = (FIXTURES / (name + ".txt")).read_bytes()
    assert data.endswith(b"\n")
    return data


def launch(binary, home, args, *, stdin, grant, stdout=subprocess.PIPE):
    env = {"HOME": str(home), "TMPDIR": str(home), "TMP": str(home), "TEMP": str(home),
           "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    return subprocess.run(
        ["/usr/bin/sandbox-exec", "-p", NO_EFFECTS, str(binary), *args],
        env=env, cwd=home, pass_fds=(grant,), stdin=stdin, stdout=stdout,
        stderr=subprocess.PIPE, timeout=8, check=False,
    )


def unread(reader, sentinel):
    # A drain by the candidate must fail this assertion without waiting for EOF.
    os.set_blocking(reader, False)
    received = bytearray()
    while len(received) <= len(sentinel):
        try:
            chunk = os.read(reader, len(sentinel) + 1 - len(received))
        except BlockingIOError:
            break
        if not chunk:
            break
        received += chunk
    assert received == sentinel, ("pipe contents changed", len(sentinel), len(received))


def probe(binary, home, argv, *, status=0, stdout=None, stderr=None):
    with pipe() as (stdin, stdin_writer), pipe() as (grant, grant_writer):
        assert os.write(stdin_writer, STDIN_SENTINEL) == len(STDIN_SENTINEL)
        assert os.write(grant_writer, GRANT_SENTINEL) == len(GRANT_SENTINEL)
        args = tuple(str(grant) if arg == "{fd}" else arg.replace("={fd}", f"={grant}") for arg in argv)
        result = launch(binary, home, args, stdin=stdin, grant=grant)
        assert result.returncode == status, (argv, result.returncode, result.stderr, result.stdout)
        if status == 0:
            assert result.stderr == b"", (argv, result.stderr)
        else:
            assert result.stdout == b"" and result.stderr.endswith(b"\n"), (argv, result)
            assert str(home).encode() not in result.stderr, (argv, result.stderr)
        if stdout is not None:
            assert result.stdout == stdout, (argv, result.stdout, stdout)
        if stderr is not None:
            assert result.stderr == stderr, (argv, result.stderr, stderr)
        unread(stdin, STDIN_SENTINEL)
        unread(grant, GRANT_SENTINEL)
        assert not list(home.iterdir()), (argv, list(home.iterdir()))
        return result.stdout


def check_new_help(binary, home):
    leaf = fixture("leaf")
    listing = probe(binary, home, ("ai", "--help", "--queries"), stdout=HEADING + leaf)
    assert HELP_ID.findall(listing) == [QUERY_ID]
    for alias in ("--help", "-h"):
        assert probe(binary, home, (*LEAF, alias), stdout=leaf) == listing[len(HEADING):]
    probe(binary, home, ("serve", "--help", "--quota"), stdout=fixture("serve-quota"))

    for argv in (
        ("ai", "--help", "--queries", "--queries"),
        ("ai", "--help", "--queries", "extra"),
        ("ai", "--help", "--queries", "--quota-grant-fd", "{fd}"),
        ("ai", "-h", "--queries"),
        ("ai", "--queries", "--help"),
        ("ai", "--help", "--queries=1"),
        (*LEAF, "--help", "-h"),
        (*LEAF, "-h", "extra"),
        (*LEAF, "--help=1"),
        (*LEAF, "--help", "--profile-dir", str(home), "--profile", "blue",
         "--vendor", "muse-acp", "--source", "allowance", "--quota-grant-fd={fd}"),
        ("serve", "--help", "--quota", "--quota"),
        ("serve", "--help", "--quota", "extra"),
        ("serve", "--help", "--quota", "--graphql-quota-fd", "{fd}"),
        ("serve", "--graphql-quota-fd={fd}", "--help", "--quota"),
        ("serve", "--quota", "--help"),
        ("serve", "-h", "--quota"),
        ("serve", "--help", "--quota=1"),
        ("help", "ai", "subscription-usage"),
        (*LEAF, "--skill"),
    ):
        probe(binary, home, argv, status=2)


def check_leaf_parse(binary, home):
    example, = (line.removeprefix("    example: ") for line in fixture("leaf").decode().splitlines()
                if line.startswith("    example: "))
    operands = shlex.split(example)
    assert operands[:3] == ["noko", *LEAF]
    assert operands[4] == "$ROOT" and operands[-2:] == ["--quota-grant-fd", "3"]
    operands[4], operands[-1] = str(home), "{fd}"
    separate = tuple(operands[3:])
    attached = tuple(f"{flag}={value}" for flag, value in reversed(list(zip(separate[::2], separate[1::2]))))

    # A pipe yielding EOF with invalid frame bytes exercises the production leaf's
    # successful parse followed by its local authority refusal, without any bridge.
    for tail in (separate, (*attached, "--protocol-version=1.0")):
        with pipe() as (stdin, stdin_writer):
            assert os.write(stdin_writer, STDIN_SENTINEL) == len(STDIN_SENTINEL)
            grant, writer = os.pipe()
            try:
                with os.fdopen(writer, "wb") as frame:
                    frame.write(b"synthetic invalid quota frame\n")
                args = (*LEAF, *(word.replace("{fd}", str(grant)) for word in tail))
                result = launch(binary, home, args, stdin=stdin, grant=grant)
                assert (result.returncode, result.stdout, result.stderr) == (
                    1, b"", b"noko ai subscription-usage: malformed\n",
                ), (args, result)
                unread(stdin, STDIN_SENTINEL)
            finally:
                os.close(grant)
        assert not list(home.iterdir())

    for tail in (
        (*separate, "--profile=blue"),
        (*separate, "--source", "allowance"),
        (*separate, "--authorize-launch"),
        (*separate, "--credential-fd", "4"),
        (*separate, "--executable", "relative"),
        (*separate, "--"),
        (*separate, "subscription-usage"),
        (*separate, "--profile="),
        (*separate[:-2], "--quota-grant-fd", "-3"),
        (*separate[:-2], "--quota-grant-fd=2147483648"),
        (*separate[:-2], "--quota-grant-fd=2"),
        (*separate[:-2], "--quota-grant-fd"),
        separate[:6] + separate[8:],
        separate[:3] + ("Blue",) + separate[4:],
        separate[:5] + ("not-a-vendor",) + separate[6:],
    ):
        probe(binary, home, (*LEAF, *tail), status=2, stderr=b"noko ai subscription-usage: usage\n")

    for tail in (
        (*separate, "--protocol-version=2.0"),
        separate[:5] + ("openai",) + separate[6:],
        separate[:7] + ("wham",) + separate[8:],
    ):
        probe(binary, home, (*LEAF, *tail), status=1, stderr=b"noko ai subscription-usage: unsupported\n")


def check_failed_sinks(binary, home):
    for args in (("ai", "--help", "--queries"), (*LEAF, "--help"), ("serve", "--help", "--quota")):
        with pipe() as (stdin, stdin_writer), pipe() as (grant, grant_writer):
            assert os.write(stdin_writer, STDIN_SENTINEL) == len(STDIN_SENTINEL)
            assert os.write(grant_writer, GRANT_SENTINEL) == len(GRANT_SENTINEL)
            reader, writer = os.pipe()
            os.close(reader)
            try:
                result = launch(binary, home, args, stdin=stdin, grant=grant, stdout=writer)
            finally:
                os.close(writer)
            assert result.returncode == 1, (args, result)
            assert result.stderr.endswith(b"\n") and str(home).encode() not in result.stderr
            unread(stdin, STDIN_SENTINEL)
            unread(grant, GRANT_SENTINEL)
            assert not list(home.iterdir())

        # Hold a full pipe open without draining it. The bounded sink must exit
        # with failure and leave the original bytes intact.
        with pipe() as (stdin, stdin_writer), pipe() as (grant, grant_writer), pipe() as (out, writer):
            assert os.write(stdin_writer, STDIN_SENTINEL) == len(STDIN_SENTINEL)
            assert os.write(grant_writer, GRANT_SENTINEL) == len(GRANT_SENTINEL)
            os.set_blocking(writer, False)
            total = 0
            while True:
                try:
                    total += os.write(writer, b"X" * 4096)
                except BlockingIOError:
                    break
            # Fill any space smaller than an atomic write as well.
            while True:
                try:
                    total += os.write(writer, b"X")
                except BlockingIOError:
                    break
            assert total > 0
            os.set_blocking(writer, True)
            result = launch(binary, home, args, stdin=stdin, grant=grant, stdout=writer)
            assert result.returncode == 1, (args, result)
            unread(out, b"X" * total)
            unread(stdin, STDIN_SENTINEL)
            unread(grant, GRANT_SENTINEL)
            assert not list(home.iterdir())


def check_frozen_help(binary, baseline, home, *, expected_fixture=None):
    if expected_fixture is None:
        expected_fixture = fixture

    def original(argv):
        if isinstance(baseline, dict):
            return baseline.pop(argv)
        return probe(baseline, home, argv)

    for args, name in (
        (("ai", "--help"), "ai-help"),
        (("ai", "quota", "--help"), "offline-quota-help"),
        (("serve", "--help"), "serve-help"),
        (("help", "ai"), "ai-guide"),
        (("ai", "--skill"), "ai-guide"),
    ):
        probe(binary, home, args, stdout=expected_fixture(name))

    root = original(("--help",))
    for args in (("--help",), ("-h",)):
        probe(binary, home, args, stdout=root)
    core = HELP_ID.findall(root)
    assert len(core) == len(set(core)) == 181
    assert core[72] == b"noko.ai.quota"
    assert all(item.startswith(b"noko.connector.google-service.") for item in core[159:])

    service = []
    for family, count in FAMILY_COUNTS.items():
        args = ("connector", family, "--help", "--operations")
        listing = original(args)
        probe(binary, home, args, stdout=listing)
        ids = HELP_ID.findall(listing)
        prefix = f"noko.connector.{family}.".encode()
        assert len(ids) == count and all(item.startswith(prefix) for item in ids)
        service.extend(ids)
        blocks = []
        for item in ids:
            word = item[len(prefix):].decode("ascii")
            legacy = ("connector", family, word, "--help")
            operation = (*legacy, "--operation")
            blocks.append(probe(binary, home, operation, stdout=original(operation)))
            probe(binary, home, legacy, stdout=original(legacy))
        assert listing == b"".join(blocks)
        legacy = ("connector", family, "--help")
        probe(binary, home, legacy, stdout=original(legacy))
    assert len(service) == len(set(service)) == 36
    assert not set(core).intersection(service) and QUERY_ID not in set(core + service)


def integrated_ai_fixtures():
    # The typed-decision changes added two command lines and one guide section.
    # Verify the original guide bytes before using its new section as expected text.
    additions = b"noko ai decide --help\nnoko ai decide-public --help\n"
    guide_path = FIXTURES.parents[2] / "odin/guides/text/ai.md"
    guide = guide_path.read_bytes()
    split = b"\n## Public typed decisions and extractions\n"
    previous, section, typed = guide.partition(split)
    assert section == split and previous.endswith(b"\n") and typed.endswith(b"\n")
    old_guide = fixture("ai-guide")
    header, marker, _ = old_guide.partition(b"# noko ai\n")
    assert marker and previous.count(additions) == 1
    assert header + previous.replace(additions, b"", 1) == old_guide

    old_help = fixture("ai-help")
    anchor = b"  noko ai quota --help  (separate offline command, never starts a model)\n"
    assert old_help.count(anchor) == 1
    indented = b"  " + additions.replace(b"\nnoko", b"\n  noko")
    return {
        "ai-guide": header + guide,
        "ai-help": old_help.replace(anchor, anchor + indented, 1),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=lambda name: Path(name).resolve(strict=True))
    parser.add_argument("--baseline", default=os.getenv("NOKO_QUERY_DISCOVERY_BASELINE"),
                        help="CLI built from reviewed pre-discovery commit 8d5ef35f")
    args = parser.parse_args()
    if not args.baseline:
        parser.error("supply --baseline or NOKO_QUERY_DISCOVERY_BASELINE for the frozen catalogs")
    baseline = Path(args.baseline).resolve(strict=True)
    if args.binary.samefile(baseline):
        parser.error("baseline and candidate must be independent executables")
    ai = integrated_ai_fixtures()

    def expected_fixture(name):
        return ai[name] if name in ai else fixture(name)

    with tempfile.TemporaryDirectory(prefix="noko-query-discovery-") as directory:
        home = Path(directory).resolve()
        probe(baseline, home, ("ai", "--help"), stdout=fixture("ai-help"))
        probe(baseline, home, ("help", "ai"), stdout=fixture("ai-guide"))
        probe(baseline, home, ("ai", "--skill"), stdout=fixture("ai-guide"))
        check_new_help(args.binary, home)
        check_leaf_parse(args.binary, home)
        check_failed_sinks(args.binary, home)
        check_frozen_help(args.binary, baseline, home, expected_fixture=expected_fixture)
    print("Subscription query discovery, refusals, pipe sentinels and frozen help matched.")


if __name__ == "__main__":
    main()
