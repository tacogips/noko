"""Check the Odin compiler's local source closure for one entry package."""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile


def standalone_raven_home(root):
    exe = root / "bin/raven"
    if exe.resolve() != exe or not exe.is_file() or not os.access(exe, os.X_OK):
        raise ValueError(f"expected a physical executable at {exe}")

    def query(*action):
        reply = subprocess.check_output([exe, *action, "--project", root], cwd=root,
                                        text=True).removesuffix("\n")
        path = Path(reply)
        if not path.is_absolute() or any(c in reply for c in "\n\r\0") or ".." in path.parts:
            raise ValueError(f"Raven returned an invalid path: {reply!r}")
        return path

    expected = query("builds", "path")
    if (expected.resolve() != expected or expected.is_relative_to(root) or root.is_relative_to(expected)
            or any(p.exists() and (not p.is_dir() or p.samefile(root))
                   for p in (expected, *expected.parents))):
        raise ValueError(f"invalid Raven build destination: {expected}")
    slots = ((root / ".raven", expected), (root / "_apalache-out", expected / "_apalache-out"))
    before = {}
    for slot, destination in slots:
        if os.path.lexists(destination) and (destination.is_symlink() or not destination.is_dir()):
            raise ValueError(f"expected a physical Raven output directory at {destination}")
        if os.path.lexists(slot):
            if not slot.is_symlink() or not destination.is_dir() or not slot.samefile(destination):
                raise ValueError(f"{slot} conflicts with expected output {destination}")
            before[destination] = destination.stat()
        elif os.path.lexists(destination):
            raise ValueError(f"occupied Raven destination without a matching checkout link: {destination}")

    subprocess.run([exe, "builds", "prepare", "--project", root], cwd=root, check=True)
    home = query("home")
    if home != expected or query("builds", "path") != expected:
        raise ValueError(f"prepared Raven home does not match configured placement: {home}")
    for slot, destination in slots:
        if (destination.resolve() != destination or not destination.is_dir()
                or not slot.is_symlink() or not slot.samefile(destination)):
            raise ValueError(f"{slot} conflicts with expected output {destination}")
        if destination in before and not os.path.samestat(destination.stat(), before[destination]):
            raise ValueError(f"Raven output directory was replaced: {destination}")
    return home


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("entry")
    parser.add_argument("--collection", action="append", default=[], metavar="NAME=DIR")
    parser.add_argument("--attribute", action="append", default=[], metavar="NAME")
    parser.add_argument("--define", action="append", default=[], metavar="NAME=true|false",
                        help="set a compile-time boolean for the inspected build")
    parser.add_argument("--forbid-tests-under", action="append", default=[], metavar="DIR",
                        help="reject *_test.odin in the production source closure below DIR")
    for rule in ("require", "forbid"):
        parser.add_argument("--" + rule, action="append", default=[], metavar="DIR")
    args = parser.parse_args()
    root = Path.cwd().resolve()

    def local_dir(name):
        path = Path(name).resolve()
        if not path.is_dir() or not path.is_relative_to(root):
            parser.error(f"expected a directory in the repository: {name}")
        return path

    entry = local_dir(args.entry)
    required = [local_dir(p) for p in args.require]
    forbidden = [local_dir(p) for p in args.forbid]
    production = [local_dir(p) for p in args.forbid_tests_under]
    collections = []
    for item in args.collection:
        name, sep, path = item.partition("=")
        if not (sep and name.isidentifier() and path):
            parser.error("expected --collection NAME=DIR")
        collections.append(f"-collection:{name}={local_dir(path)}")
    if any(not name.isidentifier() for name in args.attribute):
        parser.error("expected an attribute name")
    attributes = ["-custom-attribute:" + ",".join(args.attribute)] if args.attribute else []
    defines, defined = [], set()
    for item in args.define:
        match = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)=(true|false)", item)
        if not match:
            parser.error("expected --define NAME=true|false")
        if match[1] in defined:
            parser.error(f"duplicate --define name: {match[1]}")
        defined.add(match[1])
        defines.append("-define:" + item)
    active = root / ".raven"
    tools = root / "scripts"
    candidates = (root / "vendor/raven/cli/main.odin", root / "cli/main.odin")
    metadata = root / ".gitmodules"
    declared_sources = []
    if metadata.is_file():
        try:
            result = subprocess.run(
                ["git", "config", "--null", "--file", str(metadata), "--list"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            sections = {}
            for item in result.stdout.split(b"\0"):
                if not item:
                    continue
                key, separator, value = item.partition(b"\n")
                key = os.fsdecode(key)
                if key.startswith("submodule.") and "." in key[10:]:
                    section, field = key.rsplit(".", 1)
                    if field in ("path", "url"):
                        sections.setdefault(section, {})[field] = os.fsdecode(value) if separator else ""
            for section, values in sections.items():
                path = values.get("path", "")
                url = values.get("url", "").rstrip("/")
                repository = url.rsplit("/", 1)[-1].rsplit(":", 1)[-1]
                if (path == "vendor/raven" or section == "submodule.raven"
                        or repository in ("raven", "raven.git")):
                    if (not path or Path(path).is_absolute() or ".." in Path(path).parts
                            or not (root / path / "cli/main.odin").is_file()):
                        print(f"Raven submodule is not initialized; initialize {path or section} before continuing", file=sys.stderr)
                        return 1
                    declared_sources.append(root / path / "cli/main.odin")
        except (OSError, subprocess.CalledProcessError, ValueError) as error:
            print(f"Cannot read submodule declarations: {error}", file=sys.stderr)
            return 1
    if any(p.is_file() for p in (candidates[0], *declared_sources, candidates[1])):
        try:
            setup_script = tools / "raven-setup.py"
            if setup_script.is_file() and candidates[0].is_file():
                sys.path.insert(0, str(tools))
                setup = runpy.run_path(str(setup_script))
                exe = setup["bootstrap"](root, build=False)
                work = setup["placement"](exe, root, prepare=True)
            else:
                work = standalone_raven_home(root)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"Invalid Raven home: {error}", file=sys.stderr)
            return 1
    else:
        work = active
        if os.path.lexists(work) and (work.is_symlink() or not work.is_dir()):
            print("Invalid local Raven scratch directory", file=sys.stderr)
            return 1
        work.mkdir(exist_ok=True)
    if (tools / "check_modes.py").is_file():
        sys.path.insert(0, str(tools))
        import check_modes

        mode = check_modes.tool()
    else:
        # The single-file standalone adapter has no release mode.
        mode = "-o:none"

    with tempfile.TemporaryDirectory(dir=work, prefix="deps.") as tmp:
        report = Path(tmp) / "files.json"
        status = subprocess.run([
            "odin", "build", str(entry), mode, *collections, *attributes, *defines,
            "-build-mode:obj", "-no-entry-point",
            f"-out:{tmp}/entry.o", "-export-dependencies:json",
            f"-export-dependencies-file:{report}",
        ])
        if status.returncode:
            return 1
        sources = {Path(f).resolve() for f in json.loads(report.read_text())["source_files"]}
    dirs = {path.parent for path in sources}
    if entry not in dirs:
        parser.error("no entry package sources in compiler output")
    for path in sorted(dirs):
        if path.is_relative_to(root):
            print(path.relative_to(root))
    failed = False
    for path in sorted(sources):
        if path.name.endswith("_test.odin") and any(path.is_relative_to(p) for p in production):
            print("test source in production", path.relative_to(root))
            failed = True
    for want, rules in ((True, required), (False, forbidden)):
        for rule in rules:
            if any(path.is_relative_to(rule) for path in dirs) != want:
                print("missing" if want else "forbidden", rule.relative_to(root))
                failed = True
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
