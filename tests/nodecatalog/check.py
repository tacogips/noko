"""Real `noko node list|search` cases on synthetic private trees.

Usage: check.py WORK NOKO CONSUMER. WORK is private scratch that does not yet
exist. Every process gets a cleared environment with HOME, XDG and temporary
paths below WORK. Nothing outside WORK is written. Nothing is deleted except
entries this script created."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
USAGE = ("noko node: usage: noko node list|search [query] [--scope auto|user|project] "
         "[--registry ID] [--refresh] [--output text|table|json]\n")
BUILTINS = ["agent", "fail", "literal", "pass"]
WIDE = ["w" * 39, "w" * 40, "w" * 41, "é" * 39]
ESCAPED = 'q"uote\\slash'


def require(ok, detail):
    if not ok:
        raise SystemExit("FAIL: " + str(detail))


class Case:
    def __init__(self, work, noko, consumer):
        self.noko, self.consumer = noko, consumer
        self.cwd, self.home, self.tmp = work / "project", work / "home", work / "tmp"
        for path in (self.cwd, self.home, self.tmp):
            path.mkdir(parents=True)

    def env(self, home=True):
        env = {"PATH": "/usr/bin:/bin", "TMPDIR": str(self.tmp), "TMP": str(self.tmp),
               "TEMP": str(self.tmp), "XDG_CONFIG_HOME": str(self.tmp / "config"),
               "XDG_STATE_HOME": str(self.tmp / "state"), "XDG_CACHE_HOME": str(self.tmp / "cache")}
        if home:
            env["HOME"] = str(self.home)
        return env

    def run(self, *args, home=True):
        result = subprocess.run([str(self.noko), "node", *args], cwd=self.cwd, env=self.env(home),
                                capture_output=True, timeout=120)
        return result.returncode, result.stdout.decode(), result.stderr.decode()

    def ids(self, *args):
        for action in ("list", "search"):
            code, out, err = self.run(action, *args, "--output", "json")
            require((code, err) == (0, ""), (action, args, code, err))
            if action == "list":
                first = out
            require(out == first, ("actions differ", args, first, out))
        return json.loads(first)["nodes"]

    def refused(self, message, *args, action="list", home=True):
        code, out, err = self.run(action, *args, home=home)
        require((code, out, err) == (1, "", f"noko node: {message}\n"), (action, args, code, out, err))


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data if isinstance(data, str) else json.dumps(data, ensure_ascii=False))


def inline(root, owner, name, ids):
    path = root / owner / "workflows" / name / "workflow.json"
    write(path, {"workflowId": name, "nodes": [{"id": i} for i in ids]})
    return path


def snapshot(root):
    out = {}
    for path in sorted(root.rglob("*")):
        info = path.lstat()
        data = path.read_bytes() if path.is_file() and info.st_mode & 0o400 else None
        out[str(path.relative_to(root))] = (info.st_mode, data)
    return out


def basics(case):
    require(case.ids() == BUILTINS, "empty roots must list exactly the executable kinds")
    for action in ("list", "search"):
        require(case.run(action) == (0, "".join(i + "\n" for i in BUILTINS), ""), "text form")
        require(case.run(action, "")[1] == case.run(action)[1], "empty query matches all")
        require(case.run(action, "--output=json")[1] == '{"nodes":["agent","fail","literal","pass"]}\n', "json")
        table = "".join(f"{a:<40} {b}\n" for a, b in [("ACTION ID", "TYPE")] + [(i, "action") for i in BUILTINS])
        require(case.run(action, "--output", "table") == (0, table, ""), "table form")
        require(case.ids("ass") == ["pass"], "substring")
        for miss in ("Pass", "p.ss", "a*", " pass"):
            require(case.run(action, miss) == (0, "", ""), ("miss", miss))
            require(case.run(action, miss, "--output", "json")[1] == '{"nodes":[]}\n', "empty json")
            require(case.run(action, miss, "--output", "table")[1] == f"{'ACTION ID':<40} TYPE\n", "header")
        require(case.run(action, "--scope=user", "--output=text", "ass") == (0, "pass\n", ""), "mixed forms")
        help_text = f"Usage: noko node {action} [arguments]\nOptions: --scope --registry --refresh --output\n"
        for tail in (["-h"], ["--help"], ["--bogus", "--help"], ["a", "b", "--scope", "-h"]):
            require(case.run(action, *tail) == (0, help_text, ""), ("help precedence", tail))
        for tail in (["a", "b"], ["", "b"], ["--source", "x"], ["--scope", "bad"], ["--scope"], ["--scope="],
                     ["--scope", "user", "--scope=user"], ["--refresh=1"], ["--refresh", "--refresh"],
                     ["--output", "yaml"], ["--output", "json", "--output=json"], ["-x"], ["--"],
                     ["--registry"], ["--registry="], ["--registry", "--refresh"], ["--Scope", "user"]):
            require(case.run(action, *tail) == (2, "", USAGE), ("usage", tail, case.run(action, *tail)))
        case.refused("registry refresh is not supported offline", "--refresh", action=action)
        case.refused("HOME must be an absolute path", "--scope", "user", action=action, home=False)
        require(case.run(action, "--scope", "project", home=False)[0] == 0, "project scope needs no HOME")
        read_end, write_end = os.pipe()
        os.close(read_end)
        broken = subprocess.run([str(case.noko), "node", action], cwd=case.cwd, env=case.env(),
                                stdout=write_end, stderr=subprocess.PIPE, timeout=120)
        os.close(write_end)
        require((broken.returncode, broken.stderr) == (1, b"noko node: writing the result failed\n"),
                ("broken pipe", broken.returncode, broken.stderr))


def declarations(case):
    user_file = inline(case.home, ".noko", "u", ["user-only", "shared", "agent", ESCAPED, "é漢", *WIDE])
    bundle = case.cwd / ".riela/workflows/p"
    entries = [{"id": i, "nodeFile": f"nodes/node-{i}.json"} for i in ("proj-only", "shared")]
    write(bundle / "workflow.json", {"workflowId": "p", "nodes": entries + [
        {"id": "off", "enabled": False}, {"id": "also-off", "disabled": True}]})
    for i in ("proj-only", "shared"):
        write(bundle / f"nodes/node-{i}.json", {"id": i})
    write(bundle / "nodes/node-unreferenced.json", "{not json")
    write(case.cwd / ".riela/workflows/README.md", "not a bundle")
    write(case.cwd / ".riela/workflows/empty/notes.txt", "no declaration here")
    user = sorted(set(BUILTINS) | {"user-only", "shared", ESCAPED, "é漢", *WIDE})
    project = sorted(set(BUILTINS) | {"proj-only", "shared"})
    both = sorted(set(user) | set(project))
    before = snapshot(case.cwd), snapshot(case.home)
    for _ in range(2):
        require(case.ids() == both, ("auto", case.ids()))
        require(case.ids("--scope", "user") == user, "user scope")
        require(case.ids("--scope", "project") == project, "project scope")
    table = case.run("list", "--scope", "user", "--output", "table")[1].split("\n")[1:-1]
    require(table == [f"{i:<40} action" for i in user], ("table widths", table))
    require(case.run("search", "--scope", "user")[1] == "".join(i + "\n" for i in user), "multibyte text")
    require((snapshot(case.cwd), snapshot(case.home)) == before, "a query changed the trees")

    def consumer(action, scope, *extra):
        result = subprocess.run([str(case.consumer), action, scope, str(case.cwd), str(case.home), *extra],
                                env=case.env(), capture_output=True, timeout=120)
        return result.returncode, {line.split("\t")[0]: line.split("\t")[1:]
                                   for line in result.stdout.decode().splitlines()}

    code, rows = consumer("list", "auto")
    require(code == 0 and list(rows) == both, ("consumer", code, rows))
    require(rows["shared"] == ["false", "true", "true", "false", "false", "Metadata"], rows["shared"])
    require(rows["agent"] == ["true", "true", "false", "false", "false", "Executable"], rows["agent"])
    require(rows["proj-only"][-1] == "Metadata", "a declaration was promoted")

    original = user_file.read_text()
    user_file.write_text(original.replace("user-only", "renamed"))
    require("renamed" in case.ids() and "user-only" not in case.ids(), "stale answer")
    user_file.write_text(original)
    require(case.ids() == both, "restore")

    payload = bundle / "nodes/node-shared.json"
    workflow = bundle / "workflow.json"
    good_payload, good_workflow = payload.read_text(), workflow.read_text()
    invalid = "invalid local workflow declaration"
    link = "a source path is a link or special file"

    def poisoned(path, text, message):
        saved = path.read_text()
        path.write_text(text)
        case.refused(message)
        case.refused(message, "no-such-query", action="search")
        case.refused(message, "--scope", "project")
        require(case.ids("--scope", "user") == user, "an unselected root affected the answer")
        path.write_text(saved)
        require(case.ids() == both, "restore")

    for text in ("{", "[]", "{}", '{"nodes":{}}', '{"nodes":[{}]}', '{"nodes":[{"id":""}]}',
                 '{"nodes":[{"id":"a\\nb"}]}', '{"nodes":[{"id":"a"},{"id":"a"}]}',
                 '{"nodes":[{"id":"a","id":"b"}]}', '{"nodes":[]}x', '{"nodes":[{"id":"a","enabled":"no"}]}',
                 '{"nodes":[{"id":"shared","nodeFile":"../x.json"}]}',
                 '{"nodes":[{"id":"shared","nodeFile":"nodes/node-proj-only.json"}]}',
                 '{"nodes":[{"id":"gone","nodeFile":"nodes/node-gone.json"}]}'):
        poisoned(workflow, text, invalid)
    poisoned(payload, '{"id":"other"}', invalid)
    poisoned(payload, "{", invalid)

    def replaced(path, make, message):
        saved = path.read_bytes()
        path.unlink()
        make(path)
        case.refused(message, "--scope", "project")
        require(case.ids("--scope", "user") == user, "unselected root")
        path.rmdir() if path.is_dir() and not path.is_symlink() else path.unlink()
        path.write_bytes(saved)
        require(case.ids() == both, "restore")

    outside = case.tmp / "outside.json"
    for path, text in ((workflow, good_workflow), (payload, good_payload)):
        outside.write_text(text)
        replaced(path, lambda p: p.symlink_to(outside), link)
        replaced(path, lambda p: p.mkdir(), link)
        replaced(path, os.mkfifo, link)
        replaced(path, lambda p: os.close(os.open(p, os.O_CREAT | os.O_EXCL, 0)), "reading a source failed")
    linked = case.cwd / ".riela/workflows/linked"
    linked.symlink_to(bundle)
    case.refused(link, "--scope", "project")
    linked.unlink()
    require(case.ids() == both, "restore")


def limits(case):
    root = case.cwd / ".noko/workflows"
    big = root / "big/workflow.json"
    args = ("--scope", "project", "big-")

    def sized(size):
        head = '{"nodes":[{"id":"big-one"}]'
        return head + " " * (size - len(head) - 1) + "}"

    def nodes(count):
        return json.dumps({"nodes": [{"id": f"big-{n:04}"} for n in range(count)]})

    def nested(depth):
        return '{"nodes":[],"x":' + "[" * (depth - 1) + "]" * (depth - 1) + "}"

    limit = "a source exceeds a size limit"
    for text, expected in ((sized(1 << 20), 1), (nodes(1024), 1024), (nested(64), 0)):
        write(big, text)
        require(len(case.ids(*args)) == expected, ("at bound", expected))
    for text in (sized((1 << 20) + 1), nodes(1025), nested(65)):
        write(big, text)
        case.refused(limit, *args)
    longest = "big-" + "x" * 252
    write(big, {"nodes": [{"id": longest}]})
    require(case.ids(*args) == [longest], "256 byte ID")
    write(big, {"nodes": [{"id": longest + "x"}]})
    case.refused("invalid local workflow declaration", *args)
    shutil.rmtree(root)
    for n in range(1024):
        write(root / f"f{n:04}", "")
    require(case.ids(*args) == [], "1024 entries")
    write(root / "f1024", "")
    case.refused(limit, *args)
    shutil.rmtree(root)
    # The aggregate counts every file of the request, so use an empty home
    # and a project without other bundles.
    for n in range(16):
        write(root / f"t{n:02}/workflow.json", sized(1 << 20))
    require(case.ids(*args) == ["big-one"], "16 MiB aggregate")
    write(root / "t16/workflow.json", '{"nodes":[]}')
    case.refused(limit, *args)
    shutil.rmtree(root)
    write(root / "many-a/workflow.json", nodes(1024))
    for n in range(1, 4):
        write(root / f"many-{n}/workflow.json",
              json.dumps({"nodes": [{"id": f"big-{n}-{i:04}"} for i in range(1024)]}))
    require(len(case.ids("--scope", "project", "big-")) == 4096, "4096 rows")
    write(root / "many-z/workflow.json", '{"nodes":[{"id":"big-over"}]}')
    case.refused(limit, *args)


def stores(case):
    message = "the installed plugin store is unsafe or invalid"
    for scope, root in (("user", case.home), ("project", case.cwd)):
        plugins = root / ".noko/plugins"
        plugins.mkdir(parents=True)
        # A store directory that others may read is refused whatever it holds.
        plugins.chmod(0o755)
        require(case.ids("--scope", scope) == BUILTINS, "an empty directory is no store")
        other = "project" if scope == "user" else "user"
        for name, data in ((".registry.lock", ""), ("registry.json", '{"records":[{"enabled":false}]}')):
            (plugins / name).write_text(data)
            before = snapshot(root)
            case.refused(message, "--scope", scope)
            case.refused(message)
            case.refused(message, "no-such-query")
            require(case.run("search", "--scope", scope)[0] == 0, "search reads no store")
            require(case.run("list", "--scope", other)[0] == 0, "other scope")
            require(snapshot(root) == before, "a refusal changed the store")
            (plugins / name).unlink()
        require(case.run("list")[0] == 0, "restore")


def registry(case):
    config = {"registries": [{"id": "r1", "url": "https://github.com/owner/repo", "localPath": "reg"}]}
    current = case.cwd / ".noko/workflow-packages/registries.json"
    legacy = case.cwd / ".riela/workflow-packages/registries.json"
    package = lambda name, directory, ids: {"name": name, "directory": directory, "workflowIds": ids}
    first = case.cwd / "reg/registry-index.json"
    sibling = Path(str(case.cwd) + "-packages") / "registry-index.json"
    managed = case.home / ".noko/registries/r1/registry-index.json"
    write(current, config)
    write(first, {"packages": [package("mail", "a", ["tools/mail"]), package("post", "b", ["post/mail"]),
                               {"name": "mail", "directory": "c", "workflow": {"directory": "w/inferred-mail/"}}]})
    write(sibling, {"packages": [package("mail", "a", ["later/mail"])]})
    write(managed, {"packages": [package("mail", "m", ["managed/mail"])]})
    pick = ("--registry", "r1")

    def trees():
        return snapshot(case.cwd), snapshot(case.home), snapshot(sibling.parent)

    untouched = trees()
    every = sorted(BUILTINS + ["tools/mail", "post/mail", "inferred-mail", "managed/mail"])
    require(case.ids(*pick) == every, ("registry", case.ids(*pick)))
    require(case.ids("mail", *pick) == ["inferred-mail", "managed/mail", "tools/mail"], "package guard")
    require(case.ids("ail", *pick) == ["fail"], "substring package name")
    require(case.ids("mai", *pick) == [], "package name prefix")
    require(case.ids() == BUILTINS, "registry read without the flag")
    require(case.ids("--registry=r1", "--scope=user") == every, "registry is independent of scope")
    for action in ("list", "search"):
        case.refused("registry refresh is not supported offline", *pick, "--refresh", action=action)
    require(trees() == untouched, "a registry query or refusal changed a source")

    write(current, "{")
    write(legacy, config)
    require(case.ids() == BUILTINS, "invalid config is unread without the flag")
    case.refused("invalid package registry configuration", *pick)
    current.unlink()
    require(case.ids(*pick) == every, "legacy config when current is absent")
    legacy.unlink()
    case.refused("package registry not found", *pick)
    for bad in ({}, {"registries": {}}, {"registries": [{"id": "r1"}]},
                {"registries": [{"id": "-r", "url": "https://github.com/o/r"}]},
                {"registries": [{"id": "r1", "url": "http://github.com/o/r"}]},
                {"registries": config["registries"] * 2},
                {"registries": [dict(config["registries"][0], localPath="")]},
                {"registries": [dict(config["registries"][0], defaultBranch="a//b")]}):
        write(current, bad)
        case.refused("invalid package registry configuration", *pick)
    write(current, config)
    case.refused("package registry not found", "--registry", "other")
    longest = "r" * 80
    write(current, {"registries": [dict(config["registries"][0], id=longest)]})
    require(case.ids("--registry", longest) == [i for i in every if i != "managed/mail"], "80 byte registry ID")
    write(current, {"registries": [dict(config["registries"][0], id=longest + "r")]})
    case.refused("invalid package registry configuration", "--registry", longest)
    write(current, config)

    saved = first.read_text()
    for bad in ("{", "[]", "{}", '{"packages":[{}]}', '{"packages":[{"name":"m","directory":"d","workflowIds":"x"}]}'):
        first.write_text(bad)
        case.refused("invalid package registry index", *pick)
    write(first, {"packages": []})
    require("managed/mail" in case.ids(*pick), "a valid empty index succeeds")
    first.unlink()
    (case.cwd / "reg/packages").mkdir()
    # An empty unpacked registry adds nothing and hides no later source.
    require(case.ids(*pick) == sorted(BUILTINS + ["later/mail", "managed/mail"]), ("unpacked", case.ids(*pick)))
    (case.cwd / "reg/packages").rmdir()
    first.write_text(saved)
    require(case.ids(*pick) == every, "restore")
    for path in (first, sibling, managed):
        path.unlink()
    case.refused("package registry has no readable local source", *pick)
    write(first, {"packages": []})
    require(case.ids(*pick) == BUILTINS, "valid empty index alone")


def boundaries():
    for source in [*sorted((ROOT / "odin/nodecatalog").rglob("*.odin")), ROOT / "odin/cmd/noko/node_catalog.odin"]:
        if source.name.endswith("_test.odin") or source.parent.name == "replay":
            continue
        text = source.read_text()
        for fixture in ("tools/mail", "user-only", "proj-only", "inferred-mail", '"agent\\n'):
            require(fixture not in text, (source.name, "holds fixture data", fixture))
        require(not re.search(r'core:net|core:os/os2|core:dynlib|\bprocess_exec\b|posix\.(fork|exec|socket|connect)', text),
                (source.name, "reaches beyond local reads"))
    core = (ROOT / "odin/nodecatalog/catalog.odin").read_text()
    spelled = sorted(re.findall(r'case \.\w+:\s+return "(\w+)"', core))
    grammar = (ROOT / "odin/flowplan/graph.odin").read_text()
    admitted = sorted(word for word, name in re.findall(r'case "(\w+)": return \.(\w+)', grammar) if word == name.lower())
    runner = re.search(r"Node_Kind :: enum u8 \{(.*?)\}", (ROOT / "odin/flowcore/plan.odin").read_text(), re.S)
    executed = sorted(name.lower() for name in re.findall(r"^\s*(\w+)", re.sub(r"//.*", "", runner[1]).replace(",", "\n"), re.M))
    require(spelled == admitted, ("catalog and compiler kind spellings", spelled, admitted))
    # The local adapter lowers these typed plan kinds to Plugin execution.
    # They occupy no distinct flowcore tags and are unavailable standalone.
    adapters = {"media": "media", "native": "native"}
    require(sorted(executed + list(adapters)) == admitted, ("execution kind coverage", admitted, executed))
    view = (ROOT / "odin/flowplan/local/view.odin").read_text()
    standalone = (ROOT / "odin/noderun/plan.odin").read_text().split("builtin_of ::", 1)[1].split("\n}\n", 1)[0]
    for kind, accessor in adapters.items():
        title = kind.title()
        mapping = rf'case \.{title}:\s+if [^\n]*fp\.{accessor}\(source, fp\.Node_Index\(i\)\)[^\n]*\n\s*p\.nodes\[i\]\.kind = \.Plugin'
        require(re.search(mapping, view), ("checked Plugin execution mapping", kind))
        require(f"k != .{title} && kind_name" in standalone or
                f"k != .{title} && k !=" in standalone, ("standalone exclusion", kind))
    # The kinds add_builtins lists are the built-in ids.
    body = core[core.index("add_builtins ::"):]
    listed = re.search(r"case ([^:]+):\n\s+if !add\(", body)
    require(listed is not None, "add_builtins case list")
    added = sorted(name.strip().lstrip(".").lower() for name in listed[1].split(","))
    require(added == BUILTINS, ("built-in kinds", added))
    require(set(BUILTINS) <= set(executed), ("flowrun kinds", executed))
    main = (ROOT / "odin/cmd/noko/main.odin").read_text().splitlines()
    require(sum("node_catalog_main(" in line for line in main) == 1, "exactly one dispatch hook")
    # Near misses reach the agent fallback, so the guard is checked here and
    # never by running them.
    guard = 'if len(args) >= 3 && args[1] == "node" && (args[2] == "list" || args[2] == "search") {'
    require(sum(line.strip() == guard for line in main) == 1, "the hook matches exact words only")
    base = subprocess.run(["git", "show", "HEAD:odin/cmd/noko/main.odin"], cwd=ROOT, check=True,
                          capture_output=True, text=True).stdout.splitlines()
    remaining = iter(main)
    require(all(line in remaining for line in base), "a prior route line moved or changed")


def main():
    work = Path(sys.argv[1]).resolve()
    noko, consumer = Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
    work.mkdir()
    boundaries()
    for group in (basics, declarations, limits, stores, registry):
        base = work / group.__name__
        group(Case(base, noko, consumer))
        print("ok", group.__name__, flush=True)


if __name__ == "__main__":
    main()
