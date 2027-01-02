"""Stage the real CLI with a process-private seed command and TLS test wiring."""
from pathlib import Path
import shutil
import sys

REPO = Path(__file__).resolve().parents[3]


def replace_once(source, old, new):
    contents = source.read_text()
    assert contents.count(old) == 1, source
    return contents.replace(old, new, 1)


def stage(root):
    root.mkdir(mode=0o700)
    (root / "vendor").symlink_to(REPO / "vendor", target_is_directory=True)
    source = REPO / "odin"
    odin = root / "odin"
    # Copy Odin packages so cross-package relative imports resolve inside the
    # staged tree, including when a connector imports the transport transitively.
    shutil.copytree(source, odin, symlinks=True)
    cmd = odin / "cmd/noko"
    net = odin / "connectors/transport"
    open_signature = "client_open :: proc(c: ^Client, o: Options, allocator := context.allocator) -> Code {"
    (net / "transport.odin").write_text(replace_once(
        source / "connectors/transport/transport.odin", open_signature,
        "productivity_fixture_setup: ^Test_Setup\n\n" + open_signature.replace("o: Options", "options: Options")
        + """
	o := options
	if o.test == nil && len(o.hosts) > 0 {
		o.test = productivity_fixture_setup
	}
"""))
    main_signature = "main :: proc() {"
    (cmd / "main.odin").write_text(replace_once(source / "cmd/noko/main.odin", main_signature, main_signature + """
	if len(os.args) >= 2 && os.args[1] == "productivity-fixture-seed" {
		os.exit(productivity_fixture_seed(os.args[2:]))
	}
	if !productivity_fixture_install() {os.exit(125)}
"""))
    shutil.copyfile(Path(__file__).with_name("fixture_darwin.odin.txt"), cmd / "productivity_fixture_darwin.odin")
    return cmd


if __name__ == "__main__":
    print(stage(Path(sys.argv[1]).resolve()))
