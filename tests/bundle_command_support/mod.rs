//! Fixtures for container command nodes of bundles and packages.
//!
//! Each scenario runs against a fake Docker client, which unpacks the archive it
//! received and runs the delivered script, and (ignored by default) against a
//! real local engine named by `NOKO_E2E_CONTAINER_RUNTIME` and
//! `NOKO_E2E_CONTAINER_IMAGE`. HOME and the state directory are temporary.
#![allow(dead_code)]

use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Command, Output},
};

const IMAGE_ID: &str = "855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca";

const FAKE_DOCKER: &str = r#"#!/bin/sh
PATH=/usr/bin:/bin
printf '%s\0' "$*" >> '@STATE@/calls.log'
state='@STATE@'
for last; do :; done
case " $* " in
  *" info --format json "*) echo '{"DockerRootDir":"/var/lib/docker"}' ;;
  *" info --format "*) printf 'linux true true true true\n/var/lib/docker\n' ;;
  *" system df "*) echo '{}' ;;
  *" image inspect --format "*) echo "sha256:@ID@ linux 0" ;;
  *" image inspect "*) exit 0 ;;
  *" volume create "*) mkdir -p "$state/$last" ;;
  *" volume rm "*) rm -rf "$state/$last" "$state/$last.tar" ;;
  *" create --name="*) : ;;
  *" cp - "*) volume=${last%-load:*}; cat > "$state/$volume.tar" ;;
  *" cp "*)
    for arg; do case "$arg" in *-load:*) volume=${arg%-load:*} ;; esac; done
    if [ -f "$state/tamper" ]; then
      LC_ALL=C sed 's/bundle-marker/tamper-marker/' "$state/$volume.tar"
    else
      cat "$state/$volume.tar"
    fi ;;
  *" run --rm "*)
    program=''; volume=''; workdir=''
    while [ "$1" != '--' ]; do
      case "$1" in
        --entrypoint=*) program=${1#--entrypoint=} ;;
        --workdir=/noko/bundle/*) workdir=${1#--workdir=/noko/bundle/} ;;
        --volume=*) volume=${1#--volume=}; volume=${volume%%:*} ;;
      esac
      shift
    done
    shift 2
    if [ -n "$volume" ]; then
      tar -xf "$state/$volume.tar" -C "$state/$volume" || exit 125
      case "$program" in
        /noko/bundle/*) program="$state/$volume/${program#/noko/bundle/}" ;;
      esac
      if [ -n "$workdir" ]; then cd "$state/$volume/$workdir" || exit 125; fi
    fi
    while IFS= read -r line <&3; do export "$line"; done
    "$program" "$@" ;;
esac
"#;

pub enum Engine {
    Fake,
    Real { runtime: String, image: String },
}

impl Engine {
    /// The engine selected by the environment of the real-engine tests.
    pub fn real() -> Self {
        let read = |name: &str| {
            std::env::var(name).unwrap_or_else(|_| panic!("{name} selects the real engine"))
        };
        Self::Real {
            runtime: read("NOKO_E2E_CONTAINER_RUNTIME"),
            image: read("NOKO_E2E_CONTAINER_IMAGE"),
        }
    }
}

#[path = "../support/isolated_home.rs"]
mod isolated_home;

pub struct Host {
    pub engine: Engine,
    /// Short, because some runs bind a Unix socket below HOME.
    _short: tempfile::TempDir,
    /// Below TMPDIR: a trusted engine client may not sit under a shared root.
    private: tempfile::TempDir,
    pub root: PathBuf,
}

impl Host {
    pub fn new(engine: Engine) -> Self {
        let short = isolated_home::socket_root();
        let root = short.path().canonicalize().unwrap();
        let private = tempfile::tempdir().unwrap();
        let host = Self {
            engine,
            _short: short,
            private,
            root,
        };
        if matches!(host.engine, Engine::Fake) {
            let state = host.state();
            fs::create_dir(&state).unwrap();
            let bin = host.private.path().join("bin");
            fs::create_dir(&bin).unwrap();
            script(
                &bin.join("docker"),
                &FAKE_DOCKER
                    .replace("@STATE@", state.to_str().unwrap())
                    .replace("@ID@", IMAGE_ID),
            );
        }
        host
    }

    pub fn state(&self) -> PathBuf {
        self.private.path().canonicalize().unwrap().join("engine")
    }

    pub fn fake(&self) -> bool {
        matches!(self.engine, Engine::Fake)
    }

    pub fn sandbox(&self) -> Value {
        let (runtime, image) = match &self.engine {
            Engine::Fake => ("docker", "fixture:local"),
            Engine::Real { runtime, image } => (runtime.as_str(), image.as_str()),
        };
        json!({"backend": "container", "container": {"runtime": runtime, "image": image}})
    }

    /// A real container node, whose command comes from the image. Such a node
    /// selects its engine with `container` alone; a `sandbox` is refused.
    pub fn image_node(&self, id: &str) -> Value {
        let mut container = self.sandbox()["container"].clone();
        container["command"] = json!([
            "/bin/sh",
            "-c",
            format!("printf '{{\"node\":\"{id}\"}}\\n'")
        ]);
        json!({"id": id, "nodeType": "container", "container": container})
    }

    /// A container command node that runs `scripts/greet.sh` of its bundle.
    pub fn greet(&self, id: &str) -> Value {
        json!({"id": id, "nodeType": "command", "variables": {}, "sandbox": self.sandbox(),
            "command": {"scriptPath": "scripts/greet.sh",
                "argvTemplate": ["{{workflowInput.name}}"],
                "envTemplate": {"GREETING": id}}})
    }

    pub fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko"));
        command
            .env_clear()
            .env("HOME", &self.root)
            .env("NOKO_STATE_DIR", self.root.join("state"))
            .current_dir(&self.root);
        if self.fake() {
            command.env("PATH", self.private.path().join("bin"));
        } else {
            for name in [
                "PATH",
                "DOCKER_HOST",
                "CONTAINER_HOST",
                "XDG_RUNTIME_DIR",
                "TMPDIR",
            ] {
                if let Some(value) = std::env::var_os(name) {
                    command.env(name, value);
                }
            }
        }
        command
    }

    pub fn noko(&self, args: &[&str]) -> Output {
        self.command().args(args).output().unwrap()
    }

    pub fn calls(&self) -> Vec<String> {
        fs::read_to_string(self.state().join("calls.log"))
            .unwrap_or_default()
            .split_terminator('\0')
            .map(str::to_owned)
            .collect()
    }

    /// The stored runtime records of a session store, which hold every
    /// published node output.
    pub fn outputs(&self, store: &str) -> String {
        let database = noko_store_sqlite::schema::open(&self.root.join(store)).unwrap();
        let mut statement = database
            .connection()
            .prepare("SELECT payload FROM workflow_runtime_payloads ORDER BY rowid")
            .unwrap();
        let rows = statement
            .query_map([], |row| row.get::<_, Vec<u8>>(0))
            .unwrap();
        rows.map(|row| String::from_utf8_lossy(&row.unwrap()).into_owned())
            .collect::<Vec<_>>()
            .join("\n")
    }

    pub fn count(&self, store: &str, query: &str) -> i64 {
        noko_store_sqlite::schema::open(&self.root.join(store))
            .unwrap()
            .connection()
            .query_row(query, [], |row| row.get(0))
            .unwrap()
    }
}

pub const CALLEE_SESSIONS: &str =
    "SELECT COUNT(*) FROM workflow_runtime_snapshots WHERE parent_session_id IS NOT NULL";

pub fn script(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, text).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

pub fn write(path: &Path, value: &Value) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, value.to_string()).unwrap();
}

/// The bundle script and the helper it sources relatively. It reports whether
/// it could write into its own directory.
pub fn scripts(directory: &Path) {
    script(
        &directory.join("scripts/greet.sh"),
        "#!/bin/sh\n. \"$(dirname \"$0\")/helper.sh\"\nIFS= read -r envelope\nemit \"$1\"\n",
    );
    fs::write(
        directory.join("scripts/helper.sh"),
        "emit() {\n  writable=no\n  if (: > \"$(dirname \"$0\")/probe\") 2>/dev/null; then writable=yes; fi\n  \
         printf '{\"from\":\"bundle-marker\",\"node\":\"%s\",\"name\":\"%s\",\"directory\":\"%s\",\"writable\":\"%s\"}\\n' \
         \"$GREETING\" \"$1\" \"$(dirname \"$0\")\" \"$writable\"\n}\n",
    )
    .unwrap();
}

/// A workflow of one `nodeFile` command followed by one inline command.
pub fn bundle(host: &Host, directory: &Path, id: &str) {
    write(
        &directory.join("workflow.json"),
        &json!({
            "id": id,
            "nodes": [
                {"id": "file", "nodeFile": "nodes/file.json"},
                {"id": "inline", "kind": "command", "sandbox": host.sandbox(),
                    "command": {"executable": "scripts/greet.sh",
                        "arguments": ["{{workflowInput.name}}"],
                        "environment": {"GREETING": "inline"}}}
            ],
            "steps": [
                {"id": "file", "nodeId": "file", "transitions": [{"toStepId": "inline"}]},
                {"id": "inline", "nodeId": "inline"}
            ]
        }),
    );
    write(&directory.join("nodes/file.json"), &host.greet("file"));
    scripts(directory);
}

/// The two nodes ran their delivered script with rendered templates.
pub fn assert_greeted(host: &Host, store: &str, nodes: &[&str]) {
    let outputs = host.outputs(store);
    for node in nodes {
        assert!(
            outputs.contains(&format!("\"node\":\"{node}\"")),
            "{node}: {outputs}"
        );
    }
    assert!(outputs.contains("bundle-marker"), "{outputs}");
    assert!(outputs.contains("\"name\":\"Ada\""), "{outputs}");
    if host.fake() {
        assert!(
            !host
                .calls()
                .iter()
                .any(|call| call.contains("--mount") || call.contains("--volume=/")),
            "{:#?}",
            host.calls()
        );
    } else {
        assert!(
            outputs.contains("\"directory\":\"/noko/bundle/scripts\""),
            "{outputs}"
        );
        assert!(!outputs.contains("\"writable\":\"yes\""), "{outputs}");
    }
}

pub fn text(output: &Output) -> String {
    format!(
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}
