"""Check private scratch placement with real paths and an injected runner."""
import importlib.util
from pathlib import Path
import stat
import subprocess

import private_scratch as stock


def probe(module, work):
    preferred = work / "preferred"
    spaced = work / "with space"
    unsafe = work / "unsafe"
    fallback = work / "fallback"
    link = work / "alias"
    for directory in (preferred, spaced, unsafe, fallback):
        directory.mkdir(mode=0o700)
    unsafe.chmod(0o770)
    link.symlink_to(spaced)

    def place(name, base, alternate, *, plain, expected, command_count):
        calls = []

        def run(argv, **kwargs):
            calls.append(argv)
            result = work if argv[0] == "getconf" else alternate
            return subprocess.CompletedProcess(argv, 0, stdout=(str(result) + "\n").encode())

        before = set(work.rglob("run.*"))
        try:
            path = module.private_scratch(base, run=run, unsafe=lambda p: stock.unsafe_ancestor(p.resolve()),
                                          plain=plain)
        except SystemExit:
            path = None
        if expected is None:
            correct = path is None and set(work.rglob("run.*")) == before
        else:
            correct = (path is not None and path.parent == expected and path.is_dir()
                       and stat.S_IMODE(path.stat().st_mode) == 0o700)
        if not correct or len(calls) != command_count:
            raise AssertionError(name)

    place("plain preferred", preferred, fallback, plain=True, expected=preferred, command_count=0)
    place("default with space", spaced, fallback, plain=False, expected=spaced, command_count=0)
    place("spaced preferred", spaced, fallback, plain=True, expected=fallback, command_count=2)
    place("unsafe preferred", unsafe, fallback, plain=True, expected=fallback, command_count=2)
    place("unsafe fallback", unsafe, unsafe, plain=True, expected=None, command_count=2)
    place("spaced fallback", unsafe, spaced, plain=True, expected=None, command_count=2)
    place("linked spaced fallback", unsafe, link, plain=True, expected=None, command_count=2)


def controls(work):
    source = Path(stock.__file__).read_text()
    cases = (
        ("spaced preferred", ' or (plain and any(c.isspace() for c in str(base)))', ""),
        ("unsafe preferred", 'if unsafe(base / "x") is not None or', "if False or"),
        ("unsafe fallback", "if offending is not None:", "if False:"),
        ("spaced fallback", "if plain and any(c.isspace() for c in str(base)):", "if False:"),
        ("linked spaced fallback", "Path(found.stdout.decode().strip()).resolve()", "Path(found.stdout.decode().strip())"),
        ("default with space", ' or (plain and any(c.isspace() for c in str(base)))',
         ' or any(c.isspace() for c in str(base))'),
    )

    def trial(label, module):
        path = work / label
        path.mkdir(mode=0o700)
        probe(module, path)

    trial("clean", stock)
    for index, (wanted, old, new) in enumerate(cases):
        assert source.count(old) == 1, (wanted, old)
        stage = work / f"scratch-{index}.py"
        stage.write_text(source.replace(old, new))
        spec = importlib.util.spec_from_file_location(f"scratch_control_{index}", stage)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        try:
            trial(f"mutant-{index}", module)
        except AssertionError as error:
            assert str(error) == wanted, (wanted, error)
        else:
            raise AssertionError(f"{wanted}: scratch mutant survived")
        print(f"scratch control rejected: {wanted}", flush=True)
    trial("restored", stock)
