#!/usr/bin/env python3
"""Dispatch Noko formal checks and keep content-addressed evidence."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import tomllib

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_checks as checks  # noqa: E402


import formal_evidence as evidence  # noqa: E402
import formal_toolhash as toolhash  # noqa: E402
import formal_transcripts as transcripts  # noqa: E402
from formal_evidence import digest  # noqa: E402

DOCS_UPLOAD = "odin/connectors/googledocs/proofs/Upload.lean"
DOCS_SECONDS = 1800
DOCS_REASON = "Preserve Google Docs write_check proofs PROCESS_LIMIT for upload vector evaluation"


def docs_eval(cmd):
    return cmd == ["lean", "--run", str(ROOT / DOCS_UPLOAD)]


def label(path):
    return str(path.relative_to(ROOT) if path.is_relative_to(ROOT) else path)


def file_input(path):
    resolved = path.resolve(strict=True)
    if not resolved.is_file():
        raise ValueError(f"formal input is not a regular file: {path}")
    return {"resolved": label(resolved), "sha256": digest(resolved)}


def tree_inputs(path, suffixes=()):
    """Capture files and membership without keying incidental empty directories."""
    path = Path(path)
    if path.is_file():
        return {label(path.absolute()): file_input(path)}
    files = {}
    if not path.is_dir():
        return files

    def visit(directory, ancestors):
        resolved = directory.resolve(strict=True)
        if resolved in ancestors:
            raise ValueError(f"cyclic input root: {directory}")
        for item in sorted(directory.iterdir()):
            if item.name in {".git", ".raven", "__pycache__"}:
                continue
            if item.is_dir():
                visit(item, {*ancestors, resolved})
            elif not suffixes or item.name.endswith(suffixes):
                files[label(item.absolute())] = file_input(item)

    visit(path, set())
    return files


def sources(path, seen):
    path = Path(os.path.abspath(path))
    logical = label(path)
    if logical in seen:
        return
    seen[logical] = file_input(path)
    if path.suffix == ".qnt":
        # Lex the import operands without treating comments or ordinary
        # string contents as source dependencies.
        tokens = re.finditer(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:[^"\\]|\\.)*"|[A-Za-z_][A-Za-z_0-9]*|[^\s]',
                             path.read_text())
        previous = ""
        for match in tokens:
            token = match[0]
            if token.startswith(("//", "/*")):
                continue
            if previous == "from" and token.startswith('"'):
                name = json.loads(token)
                sibling = path.parent / name
                sources(sibling if name.endswith(".qnt") else Path(str(sibling) + ".qnt"), seen)
            previous = token


LEAN_IMPORT = re.compile(
    r"(?m)^[ \t]*(?:public[ \t]+)?(?:meta[ \t]+)?import[ \t]+"
    r"(?:all[ \t]+)?([A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)*)(?=[ \t\r\n]|$)"
)
LEAN_COMMENT_OR_STRING = re.compile(r'--[^\n]*|/-|"(?:[^"\\]|\\.)*"')
LEAN_COMMENT_ENDS = re.compile(r"/-|-/")
LEAN_TOOLCHAIN_MODULES = {"Init", "Std", "Lean", "Lake"}


def lean_import_text(text):
    """Mask comments and strings, retaining newlines for header matching."""
    pieces, start = [], 0
    while match := LEAN_COMMENT_OR_STRING.search(text, start):
        pieces.append(text[start:match.start()])
        end = match.end()
        if match[0] == "/-":
            depth = 1
            for token in LEAN_COMMENT_ENDS.finditer(text, end):
                depth += 1 if token[0] == "/-" else -1
                if depth == 0:
                    end = token.end()
                    break
            else:
                end = len(text)
        pieces.append(re.sub(r"[^\n]", " ", text[match.start():end]))
        start = end
    pieces.append(text[start:])
    return "".join(pieces)


def lean_sources(path, seen, roots, active):
    path = Path(os.path.abspath(path))
    logical = label(path)
    if logical in seen:
        return
    seen[logical] = file_input(path)
    resolved = path.resolve()
    if resolved in active:
        raise ValueError(f"cyclic Lean input: {path}")
    for module in LEAN_IMPORT.findall(lean_import_text(path.read_text())):
        name = Path(module.replace(".", "/") + ".lean")
        candidates = [path.parent, ROOT, *roots]
        for parent in path.parents:
            candidates.extend((parent, parent / "proofs"))
            if parent == ROOT:
                break
        found = False
        for directory in dict.fromkeys(candidates):
            source = directory / name
            if source.is_file():
                lean_sources(source, seen, roots, active | {resolved})
                found = True
            for suffix in (".olean", ".olean.private", ".olean.server", ".ilean"):
                obj = source.with_suffix(suffix)
                if obj.is_file():
                    seen[label(obj.absolute())] = file_input(obj)
                    found = True
        if not found and module.split(".")[0] not in LEAN_TOOLCHAIN_MODULES:
            raise ValueError(f"unresolved Lean import {module} in {path}")


def source_inputs(spec, roots=(), *, closure=None):
    files = {}
    if spec.suffix == ".lean":
        paths = [spec.parent, *roots]
        for name in ("LEAN_PATH", "RAVEN_LEAN_SRC", "RAVEN_LEAN_OLEAN"):
            paths += [Path(part or ".") for part in os.environ.get(name, "").split(os.pathsep)
                      if part or name in os.environ]
        for parent in spec.absolute().parents:
            if parent == ROOT:
                break
            if (parent / "proofs").is_dir():
                paths.append(parent / "proofs")
        source_root = Path(os.environ.get("RAVEN_LEAN_SRC") or os.environ.get("RAVEN_RUN_DIR") or ".")
        lean_sources(spec, files, [*paths, source_root], set())
        if closure is not None:
            closure.update(files)
        for directory in dict.fromkeys(paths):
            files.update(tree_inputs(directory, LEAN_INPUTS))
    else:
        sources(spec, files)
        files.update(tree_inputs(spec.parent, (".qnt",)))
    return files


LEAN_INPUTS = (".lean", ".olean", ".olean.private", ".olean.server", ".ilean", ".lean.in")


def tool_input(name, override=None):
    executable = shutil.which(override or os.environ.get("RAVEN_TOOL_" + name.upper()) or name)
    if not executable:
        return None
    path = Path(executable).absolute()
    return {"invocation": str(path), **file_input(path)}


def proof_lean_tool():
    """Resolve the same installed compiler as Raven's individual proof command."""
    if os.environ.get("RAVEN_TOOL_LEAN") or not (mise := shutil.which("mise")):
        return tool_input("lean"), True
    try:
        query = subprocess.run([mise, "where", "github:leanprover/lean4"],
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, text=True, timeout=5, check=True)
        if query.stdout.strip():
            binary = Path(query.stdout.strip()) / "bin/lean"
            if binary.is_absolute() and binary.is_file() and os.access(binary, os.X_OK):
                return tool_input("lean", override=str(binary)), True
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return tool_input("lean"), False


def native_quint(tool):
    # The pinned raw release embeds its runtime. Script installations need
    # the package inventory and Node identity instead.
    with (ROOT / tool["resolved"]).open("rb") as binary:
        return binary.read(4) in (b"\x7fELF", b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf",
                                  b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")


def environment(prefixes):
    names = {"PATH", "LANG", "LANGUAGE", "LC_ALL", "TZ", "SDKROOT", "CPATH", "LIBRARY_PATH",
             "NODE_PATH", "NODE_OPTIONS", "CC", "CFLAGS", "LDFLAGS", "GODEBUG"}
    values = {name: value for name, value in os.environ.items()
              if name in names or name.startswith(("LC_", "DYLD_", "LD_", "RAVEN_TOOL_", *prefixes))}
    # Name settings may point at a private copy of the same evaluator or
    # compiled imports. Their bytes are checked, and other roots remain literal.
    return values


def raven_config():
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "raven/config.toml"


def raven_settings(*sections):
    path = raven_config()
    if not path.is_file():
        return {}
    config = tomllib.loads(path.read_text())
    return {section: config[section] for section in sections if section in config}


def installed_tree_input(kind, directory, suffixes=()):
    """Installed distribution only. Checkout trees still use tree_inputs."""
    view = "tree:" + ",".join(suffixes)
    return toolhash.capture(store_path(), ROOT, kind, directory, {
        view: lambda inputs, root: inputs.tree(root, suffixes),
    })[view]


def veil_search_view(inputs, root):
    for entry in inputs.candidates(root, lambda _: True):
        if entry.name.startswith("rust-evaluator-") or stat.S_ISREG(inputs.scan.mode(inputs.resolve(entry))):
            inputs.tree(entry)
    for workspace in inputs.candidates(root / "veil", lambda _: True):
        marker = workspace / ".quint-built"
        if not inputs.scan.mode(inputs.resolve(marker)):
            continue
        inputs.tree(marker)
        inputs.tree(workspace, LEAN_INPUTS + ("lake-manifest.json", "lean-toolchain", ".so", ".dylib"))
        for package in inputs.candidates(workspace / ".lake/packages", lambda _: True):
            inputs.tree(package / "bin")


def veil_inputs(settings=None, *, bounded=False):
    if settings is None:
        settings = raven_settings("veil")
    override = os.environ.get("RAVEN_VEIL_HOME") or settings.get("veil", {}).get("home")
    direct = Path(override or Path.home() / ".cache/raven/veil").expanduser().absolute()
    xdg_cache = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    full = Path(override or xdg_cache / "raven/veil").expanduser().absolute()
    views = {"search": veil_search_view}
    if bounded and full == direct:
        views["bounded"] = veil_full_view
    result = toolhash.capture(store_path(), ROOT, "veil", direct, views, partial="bounded" not in views)
    if full != direct:
        # Keep the legacy direct root covered and also bind the XDG location.
        views = {"xdgSearch": veil_search_view}
        if bounded:
            views["bounded"] = veil_full_view
        result.update(toolhash.capture(store_path(), ROOT, "veil", full, views, partial=not bounded))
    return result


def veil_full_view(inputs, root):
    inputs.tree(root)


def evaluator_inputs():
    root = Path(os.environ.get("QUINT_HOME") or Path.home() / ".quint")

    def select(inputs, directory):
        for entry in inputs.candidates(directory, lambda name: name.startswith("rust-evaluator-")):
            inputs.tree(entry)

    # Private copies keep a content identity, but each has its own stat receipt.
    return toolhash.capture(store_path(), ROOT, "quint-evaluator", root,
                            {"evaluators": select}, relocatable=True)["evaluators"]


def drivers(*paths):
    return {path.name: digest(path) for path in
            (Path(__file__), Path(evidence.__file__), Path(toolhash.__file__), Path(transcripts.__file__), *paths)}


def git(directory, *args):
    return subprocess.check_output(["git", "-C", directory, *args], text=True).strip()


PLACE_SENSITIVE = re.compile(
    r"\b(?:IO|EIO|BaseIO|System|FS|include_str|initialize|builtin_initialize|"
    r"load_dynlib|extern|run_cmd|run_elab|run_meta|run_tac|by_elab|elab|elab_rules|"
    r"macro|macro_rules|syntax|declare_syntax_cat|simproc|dsimproc|native_decide|"
    r"implemented_by|unsafe|unsafeIO|unsafeEIO|unsafeBaseIO|__dir__|__file__|set_option)\b"
    r"|\bmeta\s+import\b|\bnative\s*:|\+native\b|\[\s*(?:init|builtin_init)\b"
    r"|#(?!(?:print|check)\b)\w+|\bimport\s+(?:all\s+)?(?:Lean|Lake)\b"
)


def sees_place(text):
    return bool(PLACE_SENSITIVE.search(text))


def raven_identity(binary, revision=None, *, found=None):
    """Use a matching build receipt to ignore the embedded checkout path."""
    found = found or digest(binary)
    try:
        receipt = evidence.read(ROOT / "bin/.raven-bootstrap.json")
        if receipt["executable"] != found:
            return found
        built = {name: receipt[name] for name in ("pin", "sources", "mode", "recipe")}
        if revision is not None and built["pin"] != revision:
            return found
        odin = receipt["odin"]
        if (not isinstance(odin, list) or len(odin) != 3
                or not all(isinstance(entry, str) and entry for entry in odin)
                or not all(isinstance(built[name], str) and built[name] for name in ("pin", "mode", "recipe"))
                or not isinstance(built["sources"], dict) or not built["sources"]
                or not all(isinstance(value, str) and value for value in built["sources"].values())):
            return found
        built["odin"] = odin[1:]
    except (OSError, ValueError, KeyError, TypeError):
        return found
    return "sources:" + hashlib.sha256(json.dumps(built, sort_keys=True).encode()).hexdigest()


def portable_check(record, spec, *, lean_library, closure):
    """Only normalize the checkout path for direct checks with captured inputs."""
    argv, opts = record["argv"], record["env"]
    logical = label(spec.absolute())
    if (len(argv) != 3 or argv[2] != str(spec) or record["cwd"] != str(ROOT)
            or Path(logical).is_absolute() or logical not in record["files"]
            or any(Path(name).is_absolute() or name != entry["resolved"]
                   for name, entry in record["files"].items())
            or any(opts.get(name) for name in ("NODE_PATH", "NODE_OPTIONS", "LD_PRELOAD",
                                               "DYLD_INSERT_LIBRARIES"))):
        return False
    if argv[:2] == ["quint", "check"] and spec.suffix == ".qnt":
        tools = record["tools"]
        return bool(tools["quint"] and (native_quint(tools["quint"])
                    or ("quint" in record["distributions"] and tools["node"])))
    if argv[:2] != ["lean", "prove"] or not lean_library:
        return False
    source_root = opts.get("RAVEN_LEAN_SRC")
    if (any(opts.get(name) for name in ("LEAN_PATH", "LEAN_SYSROOT", "RAVEN_LEAN_VERIFIED",
                                       "RAVEN_LEAN_OLEAN", "RAVEN_AUDIT_RESULTS"))
            or (source_root and Path(source_root).resolve() != ROOT)
            or (os.environ.get("RAVEN_RUN_DIR") and not source_root)):
        return False
    for name in closure:
        path = ROOT / name
        if path.name.endswith((".olean", ".olean.private", ".olean.server")):
            return False
        if path.suffix == ".lean":
            source = path.read_text()
            if sees_place(source):
                return False
            # Unrecognized imports and external metaprogramming modules stay
            # local even when comments separate the import and its operand.
            header = lean_import_text(source)
            imports = LEAN_IMPORT.findall(header)
            if ("«" in source or len(imports) != len(re.findall(r"\bimport\b", header))
                    or any(name.split(".")[0] in {"Lean", "Lake"} for name in imports)):
                return False
    return True


def fingerprint(argv, spec, timeout, raven, revision, extra=(), *, stream="merged", roots=(),
                actual=None, generated=False, bounded_veil=False):
    lean = spec.suffix == ".lean"
    docs = docs_eval(argv)
    search = argv[:2] in (["quint", "verify"], ["quint", "refute"])
    closure = set()
    files = source_inputs(spec, roots, closure=closure)
    for item in extra:
        files.update(tree_inputs(item))
        if not item.exists():
            raise ValueError(f"missing formal input: {item}")
    opts = environment(("LEAN_", "ELAN_", "RAVEN_LEAN_", "RAVEN_AUDIT_") if lean else ("QUINT_",))
    tools = {"raven": file_input(raven)}
    known_lean = False
    if docs:
        path_tool = tool_input("lean", override="lean")
        configured_tool = tool_input("lean")
        if (not path_tool or not configured_tool
                or actual != {name: path_tool[name] for name in ("resolved", "sha256")}
                or any(configured_tool[name] != path_tool[name] for name in ("resolved", "sha256"))):
            raise ValueError("configured Lean differs from the PATH executable")
        tools["lean"] = path_tool
    elif lean and argv[:2] == ["lean", "prove"]:
        tools["lean"], known_lean = proof_lean_tool()
    else:
        tools["lean" if lean else "quint"] = tool_input("lean" if lean else "quint")
    distributions = {}
    lean_library = False
    settings = raven_settings("veil") if search or bounded_veil else raven_settings("lean") if lean else {}
    if lean:
        for name in ("lean-toolchain", "lake-manifest.json"):
            if (ROOT / name).is_file():
                files.update(tree_inputs(ROOT / name))
        # Include installed Lean modules alongside the resolved Lean executable.
        lean_tool = tools["lean"]
        if lean_tool:
            binary = Path(lean_tool["resolved"])
            if not binary.is_absolute():
                binary = ROOT / binary
            library = binary.parents[1] / "lib/lean"
            if docs and not library.is_dir():
                raise ValueError("installed library for the PATH Lean executable is unavailable")
            if docs and os.environ.get("LEAN_SYSROOT"):
                sysroot = Path(os.environ["LEAN_SYSROOT"]).resolve()
                if (sysroot / "lib/lean").resolve() != library.resolve():
                    raise ValueError("LEAN_SYSROOT differs from the PATH Lean distribution")
            distributions["lean"] = installed_tree_input("lean", library, LEAN_INPUTS)
            lean_library = known_lean and library.is_dir()
    else:
        opts.pop("QUINT_HOME", None)
        tools.update(node=tool_input("node"), evaluator=evaluator_inputs())
        quint_tool = tools["quint"]
        if quint_tool:
            binary = Path(quint_tool["resolved"])
            if not binary.is_absolute():
                binary = ROOT / binary
            for parent in binary.parents:
                if (parent / "package.json").is_file():
                    distributions["quint"] = installed_tree_input("quint", parent)
                    break
        if search or bounded_veil:
            opts.update(environment(("RAVEN_VEIL_",)))
            opts.pop("QUINT_HOME", None)
            distributions["veil"] = veil_inputs(settings, bounded=bounded_veil)
    record = dict(version=3, files=files, argv=list(argv), executable=actual, seconds=timeout,
                  raven=revision, tools=tools, env=opts, stream=stream, stdin="devnull",
                  cwd=str(Path.cwd().resolve()), settings=settings, distributions=distributions,
                  drivers=drivers())
    tool = tools["raven"]
    if (not extra and not roots and not bounded_veil and not generated
            and (actual is None or actual == tool)
            and portable_check(record, spec, lean_library=lean_library, closure=closure)):
        identity = raven_identity(raven, revision, found=tool["sha256"])
        tools["raven"] = identity
        if opts.get("RAVEN_LEAN_SRC"):
            opts["RAVEN_LEAN_SRC"] = "."
        record.update(cwd=".", argv=[*argv[:2], label(spec.absolute())],
                      executable=identity if actual is not None else None)
    elif lean and not docs:
        record["place"] = str(ROOT)
        record["home"] = str(Path.home().resolve())
        if argv[:2] == ["lean", "prove"] and any(
                sees_place((ROOT / name).read_text()) for name in closure if name.endswith(".lean")):
            record["environmentSha256"] = evidence.key(dict(os.environ))
    if docs:
        # Bind inherited settings outside the usual formal allowlist without
        # copying arbitrary environment values into the evidence store.
        record["environmentSha256"] = evidence.key(dict(os.environ))
    # The approval gate verifies an immutable copy of the current proof.
    # Do not key the same capture on a new random run directory each time.
    run_dir = os.environ.get("RAVEN_RUN_DIR")
    if run_dir and lean and not docs:
        capture = (Path(run_dir) / "capture").resolve()
        physical = spec.resolve()
        if physical.is_relative_to(capture):
            logical = physical.relative_to(capture)
            if digest(ROOT / logical) != digest(physical):
                raise ValueError("captured proof no longer matches checkout")
            compare = source_inputs(ROOT / logical, roots)
            for name in files:
                path = Path(name)
                if path.is_absolute() and path.is_relative_to(capture):
                    counterpart = ROOT / path.relative_to(capture)
                    if not counterpart.is_file() or digest(counterpart) != files[name]["sha256"]:
                        raise ValueError("captured Lean root no longer matches checkout")
            if "environmentSha256" not in record:
                files = {name: value for name, value in files.items()
                         if not (Path(name).is_absolute() and Path(name).is_relative_to(capture))}
                files.update(compare)
                record.update(files=files, argv=[str(logical) if arg == str(spec) else arg for arg in argv])
    if generated:
        if len(extra) != 2 or spec.read_bytes() != b"".join(path.read_bytes() for path in extra):
            raise ValueError("generated Lean program differs from its reviewed source and template")
        files.pop(label(spec.absolute()))
        record["generated"] = dict(filename=spec.name, sha256=digest(spec))
        record["argv"] = [spec.name if arg == str(spec) else arg for arg in record["argv"]]
    return evidence.key(record), record


@contextlib.contextmanager
def locked(path, exclusive=True):
    with path.open("a") as f:
        fcntl.flock(f, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH)
        yield


@contextlib.contextmanager
def budget(alone):
    if os.environ.get("NOKO_CHECK_IN_SLOT") == "1":
        with checks.heavy_lock(alone):
            yield
    else:
        with checks.pool.Control() as control:
            slot = checks.take_slot(control)
        with slot, checks.heavy_lock(alone):
            yield


def stop_children(process):
    # A successful caller may have left a solver in its process group.
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGTERM)
    try:
        process.wait(timeout=2)
    except subprocess.TimeoutExpired:
        pass
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGKILL)
    process.wait()


def run(argv, limit, log, *, cwd=None, env=None, separate=False):
    with contextlib.ExitStack() as streams:
        out = streams.enter_context(log.open("xb"))
        err = streams.enter_context(log.with_name("stderr.log").open("xb")) if separate else None
        process = subprocess.Popen(argv, cwd=cwd or ROOT, env=env, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE if separate else subprocess.STDOUT,
                                   stdin=subprocess.DEVNULL, start_new_session=True)
        status = None
        try:
            stdout, stderr = process.communicate(timeout=limit)
            status = process.returncode
        except subprocess.TimeoutExpired:
            stop_children(process)
            stdout, stderr = process.communicate()
            status = 124
        finally:
            stop_children(process)
            if status is None:
                stdout, stderr = process.communicate()
            out.write(stdout)
            if err is not None:
                err.write(stderr)
    return status


def mandatory_fresh():
    mode = os.environ.get("ODIN_CHECK_RELEASE", "")
    fresh = os.environ.get("RAVEN_VERIFY_FRESH", "")
    if mode not in ("", "1") or fresh not in ("", "0", "1"):
        raise ValueError("invalid formal freshness or Odin check mode")
    return mode == "1" or fresh == "1" or any(
        os.environ.get(name, "").lower() in {"1", "true"} for name in ("CI", "GITHUB_ACTIONS")
    )


def report(row, reused=False):
    for name, stream in (("stdout", sys.stdout), ("stderr", sys.stderr)):
        entry = row["streams"].get(name)
        if entry:
            path = Path(entry["path"])
            data = path.read_bytes()
            if len(data) != entry["length"] or hashlib.sha256(data).hexdigest() != entry["sha256"]:
                raise ValueError(f"formal transcript changed while reporting: {path}")
            stream.buffer.write(data)
            stream.flush()
    return row["exit"]


def trace_pattern(target):
    return re.escape(target.name).replace(re.escape("{test}"), ".+").replace(re.escape("{seq}"), "[0-9]+")


def trace_files(target):
    pattern = trace_pattern(target)
    return sorted(item for item in target.parent.glob("*.itf.json") if re.fullmatch(pattern, item.name))


def flag_values(argv, flag):
    values = []
    for index, argument in enumerate(argv):
        if argument == flag:
            if index + 1 == len(argv) or argv[index + 1].startswith("--"):
                raise ValueError(f"missing value for {flag}")
            values.append(argv[index + 1])
        elif argument.startswith(flag + "="):
            values.append(argument.partition("=")[2])
    return values


def trace_products(attempt, traces, command):
    items = trace_files(attempt / traces.name)
    if not items or set(items) != set(attempt.glob("*.itf.json")):
        raise ValueError("missing or unexpected ITF products")
    counts = flag_values(command, "--n-traces")
    if counts and (len(counts) != 1 or not counts[0].isdecimal() or len(items) != int(counts[0])):
        raise ValueError("trace count differs from the original command")
    return [evidence.describe(item) for item in items]


def restore(traces, products, attempt):
    if traces is None:
        return not products
    if not products or trace_files(traces):
        return False
    pattern = trace_pattern(traces)
    for entry in products:
        if not re.fullmatch(pattern, Path(entry["path"]).name):
            return False
        if not evidence.intact(entry, attempt):
            return False
    names = [Path(item["path"]).name for item in products]
    if len(set(names)) != len(names) or any(not name.endswith(".itf.json") for name in names):
        return False
    made = []
    try:
        for name, entry in zip(names, products):
            target = traces.parent / name
            with target.open("xb") as stream:
                made.append(target)
                with Path(entry["path"]).open("rb") as source:
                    shutil.copyfileobj(source, stream)
            if digest(target) != entry["sha256"]:
                raise ValueError(f"trace changed while restoring {name}")
    except BaseException:
        for target in made:
            target.unlink()
        raise
    return True


def direct_origin(folder, index, key, inputs, traces, separate):
    found = evidence.origin(index, folder)
    if not found:
        return None
    row, attempt = found
    try:
        if (row["key"], row["inputs"], row["result"], row["exit"]) != (key, inputs, "passed", 0):
            return None
        if set(row["streams"]) != ({"stdout", "stderr"} if separate else {"stdout"}):
            return None
        if docs_eval(inputs.get("argv")):
            ref = evidence.read_index(index)
            if (not ref or ref["manifest"]["path"] != str(attempt / "result.json")
                    or type(row["exit"]) is not int
                    or type(row["processExit"]) is not int or row["processExit"] != 0
                    or row["cleanup"] != "complete" or row["reason"] != DOCS_REASON
                    or row["argv"] != [inputs["tools"]["lean"]["invocation"], *inputs["argv"][1:]]
                    or row["products"] != []
                    or row["streams"]["stdout"]["path"] != str(attempt / "output.log")
                    or row["streams"]["stderr"]["path"] != str(attempt / "stderr.log")):
                return None
        if not all(evidence.intact(entry, attempt) for entry in row["streams"].values()):
            return None
        if restore(traces, row["products"], attempt):
            return row
    except (KeyError, TypeError, ValueError):
        return None
    return None


def history_status(path):
    if not path.exists():
        return None
    row = evidence.read(path)
    if row["state"] == "running":
        raise ValueError(f"search attempt interrupted with unknown outcome: {path}")
    if (row["state"] != "complete" or type(row["exit"]) is not int or type(row["retry"]) is not bool
            or type(row.get("retryUsed", row["retry"])) is not bool):
        raise ValueError(f"invalid search history: {path}")
    return row


def execute(folder, fingerprint_fn, argv, limit, reason="", prerequisite=None, traces=None,
            *, search=None, expected=None, separate=False, cwd=None, reusable=True, history_folder=None,
            reuse_only=False):
    key, inputs = fingerprint_fn()
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    index = folder / (key + ".json")
    retry = False
    fresh = mandatory_fresh()
    history = None
    if search:
        authority = history_folder or folder
        authority.mkdir(mode=0o700, parents=True, exist_ok=True)
        history = authority / ("search-" + search + ".json")
    while True:
        # A waiter must not hold an operation lock while acquiring a heavy slot.
        # Release the shared heavy lock before trying the exclusive retry.
        with budget(retry), contextlib.ExitStack() as locks:
            if history:
                locks.enter_context(locked(history.with_suffix(".lock")))
            locks.enter_context(locked(folder / (key + ".lock")))
            if fingerprint_fn()[0] != key:
                raise ValueError("formal inputs changed while waiting")
            retry_used = False
            if history:
                previous = history_status(history)
                retry_used = bool(previous and previous.get("retryUsed", previous["retry"]))
                if previous and (previous["exit"] in (3, 124) or
                                 (previous["exit"] in (-9, 137) and retry_used)):
                    print(f"formal search remains open: {history}", file=sys.stderr)
                    return previous["exit"]
                if previous and previous["exit"] in (-9, 137) and not retry:
                    retry = True
                    continue
                if retry and (not previous or previous["exit"] not in (-9, 137)):
                    retry = False
                    continue
            if reusable and not fresh and not retry:
                origin = direct_origin(folder, index, key, inputs, traces, separate)
                if not origin:
                    origin = transcripts.previous_pass(folder, inputs, traces, separate,
                                                       direct_origin, expected)
                if origin:
                    return report(origin, True)
                if history and previous and expected and not separate and traces is None:
                    reviewed = transcripts.review_combined(folder, previous, inputs, argv, expected)
                    if reviewed:
                        print("rechecked Raven transcript:", previous["log"], file=sys.stderr)
                        return report(reviewed, True)
            if reuse_only:
                raise ValueError("no verified evidence for these inputs (reuse only)")
            if prerequisite:
                prerequisite()
            attempt = Path(tempfile.mkdtemp(prefix=key[:12] + ".", dir=folder))
            log = attempt / "output.log"
            started = time.time()
            command = list(argv)
            if traces is not None:
                command[command.index("--out-itf") + 1] = str(attempt / traces.name)
            if history:
                retry_used = retry_used or retry
                evidence.write(history, dict(state="running", retry=retry, retryUsed=retry_used,
                                             log=str(log), started=started), replace=True)
            settings = {}
            if separate:
                settings["separate"] = True
            if cwd is not None:
                settings["cwd"] = cwd
            try:
                status = run(command, limit, log, **settings)
            except (SystemExit, KeyboardInterrupt, OSError) as error:
                streams = {}
                for channel, path in (("stdout", log), ("stderr", log.with_name("stderr.log"))):
                    if path.is_file():
                        streams[channel] = evidence.describe(path)
                evidence.write(attempt / "result.json", dict(
                    key=key, inputs=inputs, result="interrupted", exit=None, streams=streams,
                    cleanup="no completed verdict", argv=command, started=started,
                    finished=time.time(), error=str(error), products=[]))
                raise
            streams = {"stdout": evidence.describe(log)}
            if separate:
                streams["stderr"] = evidence.describe(log.with_name("stderr.log"))
            if history:
                evidence.write(history, dict(state="complete", retry=retry, retryUsed=retry_used,
                                             exit=status, log=str(log),
                                             streams=streams, started=started, finished=time.time()), replace=True)
            result = {0: "passed", 3: "no verdict", 124: "no verdict", -9: "killed", 137: "killed"}.get(status, "failed")
            final = status
            if fingerprint_fn()[0] != key:
                result, final = "changed inputs", 1
            if result == "passed" and expected and not expected(log):
                result, final = "unexpected verdict", 1
            products = []
            if result == "passed" and traces is not None:
                try:
                    products = trace_products(attempt, traces, command)
                    if not restore(traces, products, attempt):
                        raise ValueError("could not restore traces")
                except ValueError:
                    result, final = "invalid traces", 1
            row = dict(key=key, inputs=inputs, result=result, exit=final, processExit=status,
                       streams=streams, cleanup="complete", argv=command, retry=retry, reason=reason,
                       started=started, finished=time.time(), products=products)
            manifest = attempt / "result.json"
            evidence.write(manifest, row)
            if result == "passed" and reusable:
                evidence.write(index, {"manifest": evidence.describe(manifest)}, replace=True)
            if result != "killed" or retry_used or not history:
                return report(row)
            print(f"system kill: retry once alone, first log {log}", file=sys.stderr)
            retry = True


def execute_case(case, *, work_root, evidence, on_attempt):
    import formal_cases

    return formal_cases.execute_case(sys.modules[__name__], case, work_root=work_root,
                                     evidence=evidence, on_attempt=on_attempt)


def ensure_ready(raven):
    folder = store_path()
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    attempt = Path(tempfile.mkdtemp(prefix="veil-ready.", dir=folder))
    log = attempt / "output.log"
    command = [str(raven), "veil", "install", "--check"]
    started = time.time()
    status = run(command, 180, log)
    ready = status == 0 and bool(re.search(r"^ready\b", log.read_text(), re.M))
    evidence.write(attempt / "result.json", dict(argv=command, exit=status, ready=ready,
                                               started=started, finished=time.time(),
                                               cleanup="complete", log=evidence.describe(log)))
    if not ready:
        raise ValueError(f"Raven Veil readiness failed ({status}): {log}")


def selected_raven():
    """A local preview expires when the reviewed Noko gitlink is updated."""
    vendor = ROOT / "vendor/raven"
    external = os.environ.get("NOKO_FORMAL_RAVEN")
    if external:
        binary = Path(external).resolve(strict=True)
        return binary, binary.parents[1]
    setting = Path(git(ROOT, "rev-parse", "--absolute-git-dir")) / "noko-formal.json"
    if setting.exists():
        pin = json.loads(setting.read_text())
        if git(ROOT, "rev-parse", "HEAD:vendor/raven") == pin["replaces"]:
            owner = Path(pin["checkout"])
            binary = owner / "bin/raven"
            if git(owner, "rev-parse", "HEAD") != pin["revision"] or digest(binary) != pin["sha256"]:
                raise ValueError("local preview changed, check the Raven revision and executable")
            return binary, owner
    output = os.environ.get("RAVEN_OUTPUT_DIR")
    if output and (Path(output) / "raven").is_file():
        return Path(output).resolve() / "raven", vendor
    installed = ROOT / "bin/raven"
    if not installed.is_file():
        raise ValueError("bin/raven is missing, run: mise run noko:raven-bootstrap")
    output = subprocess.check_output([installed, "home", "--project", ROOT], cwd=ROOT, text=True)
    return Path(output.removesuffix("\n")) / "raven", vendor


def selected_revision(owner):
    if owner == ROOT / "vendor/raven":
        return git(ROOT, "rev-parse", "HEAD:vendor/raven")
    return git(owner, "rev-parse", "HEAD")


def store_path():
    return Path(os.environ.get("NOKO_FORMAL_CACHE") or checks.slot_directory() / "evidence").resolve()


def eval_command(cmd, extra):
    """Only reviewed vector producers use this entry point."""
    if docs_eval(cmd) and not extra:
        spec = Path(cmd[-1])
        if spec.resolve() != spec or not spec.is_file():
            raise ValueError("expected the regular checkout Google Docs upload source")
        cwd = Path.cwd().resolve()
        work = os.environ.get("RAVEN_RUN_DIR")
        info = cwd.stat()
        if (cwd == ROOT or info.st_mode & 0o077 or info.st_uid != os.geteuid()
                or (work is not None and cwd != (Path(work) / "proofs").resolve())):
            raise ValueError("Google Docs upload evaluation requires its private proofs directory")
        return spec, shutil.which("lean"), False
    if cmd == ["lean", "--run", "odin/connectors/gmailwrite/proofs/Upload.lean"] and not extra:
        spec = Path(cmd[-1])
        executable = shutil.which("lean")
        return spec, executable, False
    allowed = {
        ("odin/runstore/proofs/PromptReceipt.lean", "odin/runstore/proofs/PromptVectors.lean.in"),
        ("odin/runhost/proofs/PromptTurns.lean", "odin/runhost/proofs/PromptTurnsVectors.lean.in"),
    }
    if len(cmd) == 2 and tuple(map(str, extra)) in allowed:
        spec = Path(cmd[1])
        work = os.environ.get("RAVEN_RUN_DIR")
        if work and spec.resolve() == (Path(work) / "vectors/Vectors.lean").resolve():
            candidate = Path(cmd[0])
            if candidate.is_absolute() and candidate.name == "lean":
                return spec, str(candidate), True
    raise ValueError("Lean evaluation is limited to the reviewed vector producers")


def search_arguments(action, args):
    defaults = {"--init": "init", "--step": "step"}
    flags = dict(defaults)
    rest = list(args)
    if action == "refute":
        flags.update({"--seed": "42", "--sim-samples": "20000", "--sim-steps": "60"})
        if not rest or rest[0].startswith("-"):
            raise ValueError("refutation requires an explicit invariant name")
        flags["properties"] = [rest.pop(0)]
    used = set()
    while rest:
        flag, sep, value = rest.pop(0).partition("=")
        allowed = {"--main", *defaults}
        allowed |= {"--seed", "--sim-samples", "--sim-steps"} if action == "refute" else {"--invariant", "--invariants"}
        if flag not in allowed or flag in used:
            raise ValueError(f"unsupported automatic search argument: {flag}")
        used.add(flag)
        values = [value] if sep else []
        if not values and rest and not rest[0].startswith("-"):
            values.append(rest.pop(0))
        if flag == "--invariants":
            while rest and not rest[0].startswith("-"):
                values.append(rest.pop(0))
        if not values or not all(values):
            raise ValueError(f"missing search argument: {flag}")
        if flag in ("--invariant", "--invariants"):
            if "properties" in flags:
                raise ValueError("ambiguous invariant selectors")
            flags["properties"] = values
        else:
            flags[flag] = values[0]
    if "properties" not in flags:
        raise ValueError("verification requires an explicit invariant name")
    return flags


def search_identity(spec, action, arguments, limit):
    files = {}
    sources(spec, files)
    # Standalone aliases, surrounding gates, pass-store inputs and log paths
    # cannot grant a new attempt against the same model.
    model = spec.resolve()
    sources_by_path = {os.path.relpath((ROOT / name).resolve(), model.parent): entry["sha256"]
                       for name, entry in files.items()}
    return evidence.key(dict(version=1, model=model.name, sources=sources_by_path,
                             action=action, arguments=arguments, seconds=limit))


def verdict(log, action, properties):
    if action not in ("verify", "refute") or not properties or len(set(properties)) != len(properties):
        return False
    want = "violated" if action == "refute" else "holds"
    names = []
    for line in log.read_text().splitlines():
        if line.startswith("raven: no verdict"):
            return False
        if not re.match(r"^(holds|violated)\b", line):
            continue
        match = re.fullmatch(r"(holds|violated) ([^:\s,]+(?:, [^:\s,]+)*): (\S.*)", line)
        if not match or match[1] != want:
            return False
        names.extend(match[2].split(", "))
    return sorted(names) == sorted(properties)


def simulation_replay(raven, cmd):
    # Raven owns the runner build and replay. Only its Rust child uses evidence.
    original = os.environ["PATH"]
    shim = Path(__file__).resolve().parent / "simulation"
    env = dict(os.environ, NOKO_SIMULATION_PATH=original, PATH=str(shim) + os.pathsep + original)
    def replay():
        process = subprocess.Popen([str(raven), *cmd[1:]], cwd=ROOT, env=env, start_new_session=True)
        try:
            return process.wait()
        finally:
            stop_children(process)

    if os.environ.get("NOKO_CHECK_IN_SLOT") == "1":
        return replay()
    with checks.pool.Control() as control, checks.take_slot(control):
        env["NOKO_CHECK_IN_SLOT"] = "1"
        return replay()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=180)
    parser.add_argument("--reason", default="")
    parser.add_argument("--input", action="append", type=Path, default=[])
    parser.add_argument("--stdout", action="store_true", help="keep stderr separate")
    parser.add_argument("--always-run", action="store_true", help="record each invocation without reusing passes")
    parser.add_argument("--reuse-only", action="store_true", help="check saved individual evidence without launching a solver")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    opts = parser.parse_args(argv)
    cmd = opts.command
    if opts.reuse_only and (opts.always_run or cmd[:1] == ["group"] or cmd[1:3] in (["quint", "test"], ["quint", "simulate"])):
        parser.error("--reuse-only requires an individual, reusable check")
    if opts.seconds < 1 or (opts.seconds > 180 and not opts.reason.strip()):
        parser.error("use 1..180 seconds or document a longer search with --reason")
    if cmd[:1] == ["group"]:
        if len(cmd) != 2 or opts.input or opts.stdout or opts.always_run or opts.reason or opts.seconds != 180:
            parser.error("group requires one reviewed gate name")
        import formal_group
        return formal_group.dispatch(sys.modules[__name__], cmd[1])
    if not cmd:
        parser.error("expected a group or an individual formal command")
    fresh = mandatory_fresh()
    raven, owner = selected_raven()
    if cmd[0] == "bin/raven" and not raven.is_file():
        raven = ROOT / "bin/raven"

    if cmd[0] == "lean" or Path(cmd[0]).name == "lean":
        spec, executable, generated = eval_command(cmd, opts.input)
        if executable is None:
            raise ValueError("pinned Lean executable is unavailable")
        docs = docs_eval(cmd)
        if docs:
            if not opts.stdout or opts.seconds != DOCS_SECONDS or opts.reason != DOCS_REASON:
                parser.error("Google Docs upload evaluation requires its reviewed streams, limit and reason")
            executable = str(Path(executable).absolute())

        def inputs():
            if docs:
                _, current, _ = eval_command(cmd, opts.input)
                if current is None or str(Path(current).absolute()) != executable:
                    raise ValueError("PATH Lean executable changed")
            return fingerprint(cmd, spec, opts.seconds, raven, selected_revision(owner),
                               opts.input, actual=file_input(Path(executable)), generated=generated,
                               stream="separate" if opts.stdout else "merged")

        return execute(store_path(), inputs, [executable, *cmd[1:]], opts.seconds, opts.reason,
                       separate=opts.stdout, reusable=not opts.always_run, cwd=Path.cwd(), reuse_only=opts.reuse_only)
    if len(cmd) < 3 or cmd[0] not in ("raven", ".raven/raven", "bin/raven", "quint"):
        parser.error("expected raven lean prove, raven quint check/verify/refute or quint run/test")
    raw = cmd[0] == "quint"
    action = cmd[1:2] if raw else cmd[1:3]
    if action in (["quint", "test"], ["quint", "simulate"]):
        if opts.stdout or opts.input or opts.always_run or opts.reason or opts.seconds != 180:
            parser.error("replay keeps Raven's own streams, timeout and runner")
        return simulation_replay(raven, cmd)
    if raw:
        if action[0] not in ("run", "test") or flag_values(cmd, "--backend") != ["rust"]:
            parser.error("standalone Quint is for Rust simulation and named tests only")
    elif action not in (["lean", "prove"], ["quint", "check"], ["quint", "verify"], ["quint", "refute"]):
        parser.error("only individual, replay-independent proof and model commands are cacheable")
    specs = [Path(x) for x in cmd if x.endswith((".lean", ".qnt"))]
    if len(specs) != 1:
        parser.error("provide one source file")
    spec = specs[0]
    search = action in (["quint", "verify"], ["quint", "refute"])
    arguments = search_arguments(action[-1], cmd[4:]) if search else None
    argv = list(cmd) if raw else [str(raven), *cmd[1:]]
    options = list(cmd)
    traces = None
    if "--out-itf" in cmd:
        idx = cmd.index("--out-itf") + 1
        target = Path(cmd[idx])
        if not target.name.endswith(".itf.json") or not target.parent.is_dir() or trace_files(target):
            parser.error("ITF output must not overwrite previous traces")
        traces = target
        options[idx] = "{traces}/" + target.name
    if any(x.startswith(("--out=", "--out-itf=")) or x == "--out" for x in cmd):
        parser.error("unmanaged output cannot be reused")

    def inputs():
        return fingerprint(options[1:] if not raw else options, spec, opts.seconds, raven,
                           selected_revision(owner), opts.input,
                           stream="separate" if opts.stdout else "merged",
                           actual=tool_input("quint") if raw else file_input(raven))

    return execute(store_path(), inputs, argv, opts.seconds, opts.reason,
                   (lambda: ensure_ready(raven)) if search else None, traces,
                   search=search_identity(spec, action[-1], arguments, opts.seconds) if search else None,
                   expected=(lambda log: verdict(log, action[-1], arguments["properties"])) if search else None,
                   separate=opts.stdout, reusable=not opts.always_run and not fresh, reuse_only=opts.reuse_only,
                   cwd=Path.cwd(), history_folder=checks.slot_directory().resolve() / "formal-search"
                   if search else None)


if __name__ == "__main__":
    def stop(number, _frame):
        raise SystemExit(128 + number)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    try:
        status = main()
        sys.exit(128 - status if status < 0 else status)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"formal: {error}")
