"""Darwin controls for descriptor-relative staging through the public driver."""

from contextlib import contextmanager
import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import stat
import subprocess

COPY_ORDER = ("noko", "noko-app", "noko-storage")
ATTEMPT = "31" * 16
ZERO_ID = "00" * 16
ZERO_DIGEST = "00" * 32
IMAGE_LIMIT = 512 * 1024 * 1024


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def build_observer(private, env):
    source = Path(__file__).with_name("fixtures") / "stage_observer.c"
    library = private / "stage-observer.dylib"
    # Only the coordinator runs this test. The driver and all real images are
    # built separately with the pinned tools used by the delivery gates.
    subprocess.run(
        ["/usr/bin/clang", "-arch", "arm64", "-mmacosx-version-min=14.0",
         "-std=c11", "-D_DARWIN_C_SOURCE", "-Wall", "-Wextra", "-Werror",
         "-dynamiclib", source, "-o", library],
        env=env, check=True, timeout=60,
    )
    return library


def snapshot(path):
    before = path.lstat()
    if stat.S_ISDIR(before.st_mode):
        content = {p.name: snapshot(p) for p in path.iterdir()}
    elif stat.S_ISREG(before.st_mode):
        with path.open("rb") as stream:
            content = hashlib.file_digest(stream, "sha256").hexdigest()
    elif stat.S_ISLNK(before.st_mode):
        content = os.readlink(path)
    else:
        content = None
    return (before.st_dev, before.st_ino, before.st_mode, before.st_nlink,
            before.st_uid, before.st_gid, before.st_size, before.st_ctime_ns,
            before.st_mtime_ns, content)


@contextmanager
def replaced(path, saved):
    path.rename(saved)
    try:
        yield
    finally:
        if path.exists() and not path.is_symlink() and path.is_dir():
            path.rmdir()
        else:
            path.unlink(missing_ok=True)
        saved.rename(path)


class StageControls:
    def __init__(self, driver, env, observer, workspace, box, args, private):
        self.driver, self.env, self.observer = driver, env, observer
        self.workspace, self.box, self.args = workspace, box, args
        self.trace = private / "stage-syscalls"
        self.store = private / "metadata"
        self.store.mkdir(mode=0o700)
        self.external = private / "external"
        self.external.mkdir(mode=0o700)
        self.pending = workspace / f".stage-{ATTEMPT}"
        self.final = workspace / f"stage-{ATTEMPT}"
        self.evidence = self.store / f"stage-metadata-{ATTEMPT}"
        self.replacement = workspace / "replacement"
        self.last = None

    def observe(self, label, primary, *, decision=None, cleanup="None", transaction=ZERO_ID,
                publication="Unchanged", calls=1, reads=(), opens=None, stats=None, cancel_at=0,
                fail_at=0, granted=True, denied=False, fault="", target="noko", args=None,
                static=True, alternate=None, locked=True):
        if decision is None:
            decision = {
                "Pin": "Mismatch", "Image": "Mismatch", "Record": "Mismatch",
                "Membership": "Mismatch", "Icon": "Mismatch", "Authority": "Unauthorized",
                "Stale": "Stale", "None": "Allow",
            }.get(primary, "Malformed")
        if publication == "Recovery_Required":
            decision = "Recovery_Required"
        remaining = "Candidate" if transaction != ZERO_ID else "None"
        self.trace.unlink(missing_ok=True)
        if static:
            before = [snapshot(p) for p in (self.workspace, self.store, self.external)]
        env = dict(self.env, DYLD_INSERT_LIBRARIES=str(self.observer),
                   STAGE_FIXTURE_WORKSPACE=str(self.workspace), STAGE_FIXTURE_SOURCE=str(self.box),
                   STAGE_FIXTURE_TRACE=str(self.trace), STAGE_FIXTURE_FAULT=fault,
                   STAGE_FIXTURE_TARGET=target)
        if alternate is not None:
            env["STAGE_FIXTURE_ALTERNATE"] = str(alternate)
        verb = "stage-observe" if granted else "stage-observe-ungranted"
        if denied:
            verb = "stage-observe-denied"
        result = subprocess.run(
            [self.driver, verb, self.workspace, *(self.args if args is None else args),
             self.store, str(cancel_at), str(fail_at)],
            env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=90, check=False,
        )
        committed = publication == "Committed"
        require(result.returncode == (0 if committed else 1),
                f"{label}: driver exit {result.returncode}: {result.stdout!r} {result.stderr!r}")
        wanted_stderr = b"" if committed else f"{decision} {primary} {cleanup} {publication}\n".encode()
        require(result.stderr == wanted_stderr, f"{label}: outcome was {result.stderr!r}, expected {wanted_stderr!r}")
        lines = result.stdout.decode("ascii").splitlines()
        require(len(lines) == (2 if committed else 1), f"{label}: extra output {lines!r}")
        fields = lines[0].split()
        require(len(fields) == 9, f"{label}: malformed diagnostics {fields!r}")
        require(fields[:3] == [transaction, remaining, str(calls)] and
                fields[5:] == ["0", "true", "false" if committed else "true", "true"],
                f"{label}: transaction, grant, ownership or result fields: {fields!r}")
        checks, allocations = map(int, fields[3:5])
        if cancel_at:
            require(checks == cancel_at, f"{label}: wrong cancellation callback count {checks}")
        if fail_at:
            require(allocations == fail_at, f"{label}: wrong allocation boundary {allocations}")
        events = [tuple(line.split(" ", 1)) for line in self.trace.read_text().splitlines()] if self.trace.exists() else []
        names = lambda verb: [leaf for op, leaf in events if op == verb]
        require(names("lock") == (["."] if locked else []), f"{label}: workspace lock boundary")
        require(names("read") == list(reads), f"{label}: read order was {names('read')!r}")
        if opens is not None:
            require(names("open") == list(opens), f"{label}: open order was {names('open')!r}")
        if stats is not None:
            actual = list(dict.fromkeys(names("stat")))
            require(actual == list(stats), f"{label}: named stat order was {actual!r}")
        if static:
            require(before == [snapshot(p) for p in (self.workspace, self.store, self.external)],
                    f"{label}: a source, parent, linked control or metadata store changed")
            for op in ("mkdir", "unlink", "seal", "publish"):
                require(not names(op), f"{label}: unexpected {op} attempt: {events!r}")
            require(not self.pending.exists() and not self.final.exists(), f"{label}: attempted generation exists")
            if transaction == ATTEMPT:
                require(names("id") == ["fixed"], f"{label}: recovery transaction is the attempted generation")
        for attempted in (self.workspace, self.workspace.with_name(self.workspace.name + ".held")):
            if attempted.exists():
                fd = os.open(attempted, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                finally:
                    os.close(fd)
        self.last = names
        if committed:
            require(lines[1].split()[0] == ATTEMPT, f"{label}: committed a different generation")
            return lines[1].split()
        return allocations


def static_controls(c, receipt, image, forbidden):
    original_record = c.box / "build.record"
    saved = c.external / "saved"
    identity = dict(publication="Recovery_Required", transaction=ATTEMPT)
    for position, leaf in enumerate(COPY_ORDER):
        path = c.box / leaf
        earlier = COPY_ORDER[:position]
        with replaced(path, saved):
            os.mkfifo(path)
            path.chmod(0o755)
            c.observe(f"{leaf} writerless FIFO", "Identity", reads=earlier, opens=earlier,
                      stats=(*earlier, leaf), **identity)
            path.unlink()
            path.symlink_to(saved)
            c.observe(f"{leaf} symlink", "Identity", reads=earlier, opens=earlier, **identity)
            path.unlink()
            os.link(saved, path)
            c.observe(f"{leaf} external hard link", "Identity", reads=earlier, opens=earlier, **identity)
            path.unlink()
            os.link(c.box / COPY_ORDER[(position + 1) % len(COPY_ORDER)], path)
            first_unsafe = min(position, (position + 1) % len(COPY_ORDER))
            c.observe(f"{leaf} sibling alias", "Identity", reads=COPY_ORDER[:first_unsafe],
                      opens=COPY_ORDER[:first_unsafe], **identity)
            path.unlink()
            path.mkdir(mode=0o755)
            path.chmod(0o755)
            c.observe(f"{leaf} directory", "Identity", reads=earlier, opens=earlier, **identity)
        path.chmod(0o700)
        try:
            c.observe(f"{leaf} wrong mode", "Identity", reads=earlier, opens=earlier, **identity)
        finally:
            path.chmod(0o755)
        subprocess.run(["/bin/chmod", "+a", "everyone allow read", path], env=c.env, check=True, timeout=15)
        try:
            c.observe(f"{leaf} ACL", "Identity", reads=earlier, opens=COPY_ORDER[:position + 1], **identity)
        finally:
            subprocess.run(["/bin/chmod", "-N", path], env=c.env, check=True, timeout=15)
        with replaced(path, saved):
            c.observe(f"{leaf} missing", "Membership", calls=0, opens=())
            saved.rename(path.with_name(leaf.upper()))
            try:
                c.observe(f"{leaf} case replacement", "Membership", calls=0, opens=())
            finally:
                path.with_name(leaf.upper()).rename(saved)
        c.observe(f"{leaf} restored", "Cancelled", reads=COPY_ORDER, opens=COPY_ORDER, cancel_at=5)
    extra = c.box / "extra"
    extra.write_bytes(b"extra")
    try:
        c.observe("extra build name", "Membership", calls=0, opens=())
    finally:
        extra.unlink()

    cli, app, worker = (c.box / leaf for leaf in COPY_ORDER)
    for label, size, primary, reads in (
        ("zero", 0, "Bounds", ()),
        ("shorter", len(image) - 1, "Pin", ("noko",)),
        ("longer", len(image) + 1, "Pin", ("noko",)),
        ("limit", IMAGE_LIMIT, "Pin", ("noko",)),
        ("over limit", IMAGE_LIMIT + 1, "Bounds", ()),
    ):
        with cli.open("r+b") as file:
            file.truncate(size)
        try:
            c.observe(f"image size {label}", primary, reads=reads, opens=("noko",))
        finally:
            cli.write_bytes(image)

    def repin(role, product):
        member = len(product).to_bytes(8, "big") + hashlib.sha256(product).digest()
        data = receipt.replace(receipt.image_spans[role], member)
        original_record.write_bytes(data)
        return [c.args[0], hashlib.sha256(data).hexdigest(), *c.args[2:]]

    with replaced(worker, saved):
        os.mkfifo(worker)
        worker.chmod(0o755)
        c.observe("missing grant precedes FIFO", "Authority", granted=False, calls=0, opens=(), stats=())
        c.observe("denied grant precedes FIFO", "Authority", denied=True, opens=(), stats=())
        app.write_bytes(forbidden)
        try:
            c.observe("stale app digest precedes FIFO", "Pin", reads=COPY_ORDER[:2],
                      opens=COPY_ORDER[:2], stats=COPY_ORDER[:2])
            repinned = repin(0, forbidden)  # The receipt starts with App.
            c.observe("repinned app image precedes FIFO", "Image", args=repinned,
                      reads=COPY_ORDER[:2], opens=COPY_ORDER[:2], stats=COPY_ORDER[:2])
        finally:
            original_record.write_bytes(receipt.data)
            app.write_bytes(image)
    # The opaque fixture signature bytes may differ without changing the load
    # commands. The record, not inode identity, authorizes the independent leaf.
    changed_signature = image[:-1] + bytes([image[-1] ^ 1])
    with replaced(cli, saved):
        cli.write_bytes(changed_signature)
        cli.chmod(0o755)
        try:
            c.observe("stale CLI digest for independent image", "Pin", reads=("noko",), opens=("noko",))
            c.observe("corrected CLI digest for independent image", "Cancelled", args=repin(1, changed_signature),
                      reads=COPY_ORDER, opens=COPY_ORDER, cancel_at=5)
        finally:
            original_record.write_bytes(receipt.data)
    cli.write_bytes(image + b"changed")
    app.chmod(0o700)
    try:
        c.observe("CLI pin precedes app mode", "Pin", reads=("noko",), opens=("noko",), stats=("noko",))
    finally:
        cli.write_bytes(image)
        app.chmod(0o755)

    args = c.args
    c.observe("zero build pin precedes bad icon", "Pin", calls=0,
              args=[ZERO_ID, *args[1:3], ZERO_DIGEST], opens=(), locked=False)
    other_generation = "23" * 16 if args[0] != "23" * 16 else "45" * 16
    c.observe("bad icon precedes missing source", "Icon", calls=0,
              args=[other_generation, *args[1:3], ZERO_DIGEST], opens=(), locked=False)
    c.observe("missing generation", "IO", calls=0, args=[other_generation, *args[1:]], opens=())
    c.box.chmod(0o755)
    try:
        c.observe("wrong source mode", "Identity", decision="Mismatch", calls=0, opens=(), stats=())
    finally:
        c.box.chmod(0o700)
    wrong_box = c.workspace / f"build-{other_generation}"
    c.box.rename(wrong_box)
    try:
        c.observe("record from wrong generation", "Record", calls=0, args=[other_generation, *args[1:]], opens=())
    finally:
        wrong_box.rename(c.box)
    modified = receipt.data + b"x"
    original_record.write_bytes(modified)
    try:
        c.observe("bad record pin precedes denied grant", "Pin", denied=True, calls=0, opens=(), stats=())
        c.observe("repinned bad record precedes denied grant", "Record", denied=True, calls=0, opens=(), stats=(),
                  args=[args[0], hashlib.sha256(modified).hexdigest(), *args[2:]])
    finally:
        original_record.write_bytes(receipt.data)


def fault_controls(c, private, archive, image):
    identity = dict(publication="Recovery_Required", transaction=ATTEMPT)
    for at in range(1, 6):
        c.observe(f"cancel at callback {at}", "Cancelled", calls=int(at > 1), cancel_at=at,
                  reads=COPY_ORDER[:max(0, at - 2)], opens=COPY_ORDER[:max(0, at - 2)])
        require(c.last("id") == ([] if at == 1 else ["fixed"]), f"cancel at callback {at}: attempted ID")
    c.observe("zero attempted id", "IO", fault="zero-id", opens=())
    require(c.last("id") == ["zero"], "zero ID fault did not reach the boundary")
    count = c.observe("measure preflight allocations", "Cancelled", reads=COPY_ORDER,
                      opens=COPY_ORDER, cancel_at=5)
    require(count >= 4, f"preflight allocation coverage: {count}")
    for at in range(1, count + 1):
        earlier = COPY_ORDER[:max(0, at - (count - 2))]
        c.observe(f"allocation {at} of {count}", "Allocation", fail_at=at, reads=earlier,
                  calls=int(at > count - 3))

    c.observe("EINTR retry", "Cancelled", fault="eintr", cancel_at=5,
              reads=("noko", *COPY_ORDER), opens=COPY_ORDER)
    c.observe("one byte then premature EOF", "IO", fault="short-eof", reads=("noko", "noko"))
    c.observe("named stat error", "IO", fault="named-stat", opens=())
    c.observe("open error", "IO", fault="open", opens=("noko",))
    c.observe("final named stat error", "Identity", fault="finish-stat", reads=("noko",), **identity)
    for fault in ("member-close", "read-close"):
        c.observe(fault, "Recovery_Required", fault=fault, reads=("noko",),
                  **identity)
    for fault in ("source-close", "lock-close"):
        c.observe(fault, "Cancelled", cleanup="Recovery_Required", fault=fault, cancel_at=5,
                  reads=COPY_ORDER, opens=COPY_ORDER, publication="Recovery_Required")
        require(c.last("close").count("lock") == 1, f"{fault}: lock release")
        require(c.last("close").count("source") == 1, f"{fault}: source release")
    for fault in ("source-close", "lock-close"):
        worker = c.box / "noko-storage"
        worker.chmod(0o700)
        try:
            c.observe(f"identity and {fault}", "Identity", cleanup="Recovery_Required",
                      fault=fault, reads=COPY_ORDER[:2], opens=COPY_ORDER[:2], **identity)
        finally:
            worker.chmod(0o755)

    for fault, primary, cleanup, target, reads, retain in (
        ("before-open-replace", "Identity", "Identity", "noko", (), False),
        ("before-open-fifo", "Identity", "Identity", "noko", (), False),
        ("before-open-symlink", "IO", "Identity", "noko", (), False),
        ("during-read", "Identity", "None", "noko", ("noko",), False),
        ("source-drift", "Stale", "Identity", "noko-storage", COPY_ORDER, False),
        ("source-substitution", "Stale", "Identity", "noko-storage", COPY_ORDER, False),
        ("late-alias", "Identity", "Identity", "noko-storage", (*COPY_ORDER, *COPY_ORDER[:2]), True),
        ("late-fifo", "Identity", "Identity", "noko-storage", (*COPY_ORDER, *COPY_ORDER[:2]), True),
        ("late-pin", "Pin", "None", "noko-storage", (*COPY_ORDER, *COPY_ORDER), False),
        ("foreign-child", "Pin", "Membership", "noko-storage", (*COPY_ORDER, *COPY_ORDER), True),
        ("changed-stamp", "Pin", "Identity", "noko-storage", (*COPY_ORDER, *COPY_ORDER), True),
        ("pending-close", "Pin", "Recovery_Required", "noko-storage", (*COPY_ORDER, *COPY_ORDER), True),
    ):
        case = archive(c, private, fault)
        if fault.endswith("-fifo"):
            os.mkfifo(case.replacement)
            case.replacement.chmod(0o755)
        elif fault in ("before-open-replace", "source-drift", "late-alias"):
            case.replacement.write_bytes(image)
            case.replacement.chmod(0o755)
        member = case.box / target
        original = member.stat()
        stable_parent = snapshot(case.store)
        stable_siblings = {p.name: snapshot(p) for p in case.box.iterdir() if p != member}
        stable_external = snapshot(case.external)
        if fault == "late-pin":
            outcome = {}
        elif primary == "Identity" or retain:
            outcome = identity
        else:
            outcome = dict(publication="Recovery_Required")
        case.observe(fault, primary, cleanup=cleanup, fault=fault, target=target, reads=reads,
                     static=False, **outcome)
        require(case.last("mutate") == ["source" if fault == "source-substitution" else target],
                f"{fault}: fault did not take effect")
        require(not case.final.exists() and snapshot(case.store) == stable_parent and
                snapshot(case.external) == stable_external, f"{fault}: publication or evidence changed")
        require(not case.last("seal") and not case.last("publish") and
                all(not leaf.startswith(".probe-") for leaf in case.last("mkdir")), f"{fault}: entered publish path")
        late = fault.startswith("late-") or fault in ("foreign-child", "changed-stamp", "pending-close")
        require(case.last("mkdir").count(case.pending.name) == int(late),
                f"{fault}: incorrect private creation boundary")
        require(case.pending.exists() == retain, f"{fault}: incorrect private tree retention")
        old_source = case.workspace / "held-source" if fault == "source-substitution" else case.box
        require({name: snapshot(old_source / name) for name in stable_siblings} == stable_siblings,
                f"{fault}: unrelated source members changed")
        if fault in ("before-open-replace", "source-drift"):
            require(member.stat().st_ino != original.st_ino and member.read_bytes() == image,
                    f"{fault}: replacement is not an identical-byte different inode")
        if fault in ("late-pin", "during-read", "foreign-child", "changed-stamp", "pending-close"):
            require(member.stat().st_ino == original.st_ino and member.read_bytes() == b"X" + image[1:],
                    f"{fault}: expected in-place byte change")
        if fault in ("late-alias", "late-fifo", "foreign-child", "changed-stamp"):
            require(not case.last("unlink"), f"{fault}: attempted to remove an uncertain object")
            contents = case.pending / "Noko.app/Contents"
            require((contents / "Info.plist").is_file() and (contents / "MacOS/noko").read_bytes() == image and
                    (contents / "MacOS/noko-app").read_bytes() == image and
                    not (contents / "MacOS/noko-storage").exists(), f"{fault}: partial tree contents")
        if fault == "foreign-child":
            require((case.pending / "foreign").read_bytes() == b"keep", "foreign child was not preserved")
        if fault == "changed-stamp":
            require(case.last("stamp"), "changed provenance stamp was not checked")
        if fault in ("before-open-replace", "before-open-fifo", "before-open-symlink", "during-read",
                     "source-drift", "source-substitution"):
            require(not case.last("mkdir") and not case.last("unlink"),
                    f"{fault}: performed a stage write before recipient validation")
        if fault == "late-pin":
            require(case.last("unlink")[-1:] == [case.pending.name], "eligible late pin did not remove its owned box")
        if fault == "pending-close":
            require(not list(case.pending.iterdir()) and case.pending.name not in case.last("unlink"),
                    "failed close did not fence box removal")

    case = archive(c, private, "workspace substitution")
    alternate = case.external / "alternate"
    alternate.mkdir(mode=0o700)
    before = snapshot(case.box)
    case.observe("workspace changed under lock", "Identity", decision="Mismatch", calls=0,
                 fault="workspace-replaced", alternate=alternate, static=False, opens=())
    held = case.workspace.with_name(case.workspace.name + ".held")
    require(not list(case.workspace.iterdir()) and snapshot(held / case.box.name) == before and
            not list(case.store.iterdir()), "workspace substitution changed either input")
    require(case.last("mutate") == ["workspace"] and not any(
        case.last(op) for op in ("mkdir", "unlink", "seal", "publish", "id")), "workspace substitution write attempt")


def archive_case(c, private, label):
    parent = private / label
    parent.mkdir(mode=0o700)
    workspace = parent / "workspace"
    workspace.mkdir(mode=0o700)
    box = workspace / c.box.name
    shutil.copytree(c.box, box)
    return StageControls(c.driver, c.env, c.observer, workspace, box, c.args, parent)


def real_controls(driver, env, workspace, box, args, private):
    """Reach sealing and publication with the same runnable products as check.py."""
    private.mkdir(mode=0o700)
    observer = build_observer(private, env)
    baseline = StageControls(driver, env, observer, workspace, box, args, private)
    reads = (*COPY_ORDER, *COPY_ORDER)
    for fault, primary, publication in (
        ("seal", "IO", "Recovery_Required"),
        ("move", "IO", "Recovery_Required"),
        ("post-move", "Recovery_Required", "Recovery_Required"),
        ("clean", "None", "Committed"),
    ):
        c = archive_case(baseline, private, fault)
        original = snapshot(c.box)
        pin = c.observe(f"real products {fault}", primary, fault=fault, publication=publication,
                        transaction=ZERO_ID if fault == "clean" else ATTEMPT, reads=reads, static=False)
        require(snapshot(c.box) == original and c.last("seal") == [c.evidence.name],
                f"{fault}: source changed or never reached independent seal")
        require(c.last("publish") == ([] if fault == "seal" else [c.final.name]),
                f"{fault}: exclusive move boundary")
        require(c.evidence.exists() == (fault != "seal"), f"{fault}: evidence presence")
        require(c.pending.exists() == (fault in ("seal", "move")), f"{fault}: pending generation")
        require(c.final.exists() == (fault == "clean"), f"{fault}: final generation")
        require((c.workspace / "displaced-stage").exists() == (fault == "post-move"),
                f"{fault}: post-move fault boundary")
        require(c.pending.name not in c.last("unlink") and c.final.name not in c.last("unlink"),
                f"{fault}: attempted removal after sealing")
        if pin:
            inspected = subprocess.run([driver, "inspect", c.workspace, *pin], env=env,
                                       capture_output=True, timeout=30, check=True)
            require(inspected.stderr == b"" and inspected.stdout.endswith(b" 1\n"),
                    "clean public native stage did not inspect")
