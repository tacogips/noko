//! Mesh administration commands.
use super::{Invocation, Parsed, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_mesh::{
    identity::ListenPolicy,
    ids::{EnvId, TailcatPeerId},
    rpc::NodeRole,
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, future::Future, net::SocketAddr, path::Path, pin::Pin};
use tokio_util::sync::CancellationToken;

pub(crate) fn help(_: TopLevel) -> &'static str {
    "Usage: noko mesh <init|peer|serve|nodes|telemetry|delegate-policy> [arguments]\n  init --env-id ID --role main|sub [--listen IP:PORT] --tailscale-socket PATH [--reset]\n  peer add ENV --peer-id ID --role main|sub [--addr IP:PORT]\n  peer remove ENV | peer list\n  serve | nodes [--output text|json] | telemetry [NODE] [--output text|json]\n  delegate-policy set NODE --allow-tags TAGS | show NODE"
}

struct MeshCommand {
    action: String,
    args: Vec<String>,
    opts: BTreeMap<String, String>,
    reset: bool,
}
fn usage(message: impl Into<String>) -> UsageError {
    UsageError(message.into())
}
fn role(value: &str) -> Result<NodeRole, UsageError> {
    match value {
        "main" => Ok(NodeRole::Main),
        "sub" => Ok(NodeRole::Sub),
        _ => Err(usage("role must be main or sub")),
    }
}
fn required<'a>(opts: &'a BTreeMap<String, String>, key: &str) -> Result<&'a str, UsageError> {
    opts.get(key)
        .map(String::as_str)
        .ok_or_else(|| usage(format!("missing --{key}")))
}
pub(crate) fn parse(_: TopLevel, argv: &[String]) -> Parsed {
    let mut iter = argv.iter();
    let action = iter
        .next()
        .ok_or_else(|| usage(help(TopLevel::Mesh)))?
        .clone();
    let mut args = Vec::new();
    let mut opts = BTreeMap::new();
    let mut reset = false;
    while let Some(arg) = iter.next() {
        if arg == "--reset" {
            if reset {
                return Err(usage("duplicate --reset"));
            }
            reset = true;
        } else if let Some(name) = arg.strip_prefix("--") {
            let (name, value) = if let Some((n, v)) = name.split_once('=') {
                (n, v.to_owned())
            } else {
                (
                    name,
                    iter.next()
                        .ok_or_else(|| usage(format!("missing value for --{name}")))?
                        .clone(),
                )
            };
            if value.is_empty()
                || value.starts_with("--")
                || opts.insert(name.to_owned(), value).is_some()
            {
                return Err(usage(format!("invalid --{name}")));
            }
        } else {
            args.push(arg.clone());
        }
    }
    let allowed: &[&str] = match (action.as_str(), args.first().map(String::as_str)) {
        ("init", _) if args.is_empty() => &["env-id", "role", "listen", "tailscale-socket"],
        ("peer", Some("add")) if args.len() == 2 => &["peer-id", "role", "addr"],
        ("peer", Some("remove")) if args.len() == 2 => &[],
        ("peer", Some("list")) if args.len() == 1 => &["output"],
        ("serve", _) if args.is_empty() => &[],
        ("nodes", _) if args.is_empty() => &["output"],
        ("telemetry", _) if args.len() <= 1 => &["output"],
        ("delegate-policy", Some("set")) if args.len() == 2 => &["allow-tags"],
        ("delegate-policy", Some("show")) if args.len() == 2 => &[],
        _ => return Err(usage(help(TopLevel::Mesh))),
    };
    if opts.keys().any(|k| !allowed.contains(&k.as_str())) || (reset && action != "init") {
        return Err(usage("invalid mesh option"));
    }
    if let Some(out) = opts.get("output")
        && !matches!(out.as_str(), "text" | "json")
    {
        return Err(usage("output must be text or json"));
    }
    if action == "init" {
        required(&opts, "env-id")?
            .parse::<EnvId>()
            .map_err(|e| usage(e.to_string()))?;
        let r = role(required(&opts, "role")?)?;
        if !Path::new(required(&opts, "tailscale-socket")?).is_absolute() {
            return Err(usage("tailscale socket path must be absolute"));
        }
        if r == NodeRole::Sub && !opts.contains_key("listen") {
            return Err(usage("sub requires --listen"));
        }
        if let Some(addr) = opts.get("listen") {
            let bind: SocketAddr = addr.parse().map_err(|_| usage("invalid listen address"))?;
            ListenPolicy::Tailnet { bind }
                .validate_bind()
                .map_err(|_| usage("listen address must be on the tailnet"))?;
        }
    }
    if action == "peer" && args[0] == "add" {
        args[1].parse::<EnvId>().map_err(|e| usage(e.to_string()))?;
        required(&opts, "peer-id")?
            .parse::<TailcatPeerId>()
            .map_err(|e| usage(e.to_string()))?;
        role(required(&opts, "role")?)?;
        if let Some(addr) = opts.get("addr") {
            addr.parse::<SocketAddr>()
                .map_err(|_| usage("invalid peer address"))?;
        }
    }
    if action == "delegate-policy" && args[0] == "set" {
        let tags: Vec<String> = required(&opts, "allow-tags")?
            .split(',')
            .map(str::to_owned)
            .collect();
        noko_mesh::telemetry::validate_tags(&tags).map_err(|e| usage(e.to_string()))?;
    }
    Ok(Box::new(MeshCommand {
        action,
        args,
        opts,
        reset,
    }))
}
impl Invocation for MeshCommand {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            let result = if self.action == "serve" {
                crate::composition::mesh::serve_sub(ctx, cancel).await
            } else {
                self.run(ctx)
            };
            match result {
                Ok(()) => ExitStatus::Success,
                Err(e) => {
                    eprintln!("{e}");
                    ExitStatus::Failure
                }
            }
        })
    }
}
impl MeshCommand {
    fn run(&self, ctx: &Composition) -> Result<(), String> {
        let db = noko_mesh::db::open(&ctx.app_root.join("mesh/mesh.sqlite"), ctx.clock().as_ref())
            .map_err(|e| e.to_string())?;
        let c = db.connection();
        c.execute_batch("CREATE TABLE IF NOT EXISTS mesh_config (singleton INTEGER PRIMARY KEY CHECK(singleton=1), env_id TEXT NOT NULL, role TEXT NOT NULL, listen TEXT, tailscale_socket TEXT NOT NULL); CREATE TABLE IF NOT EXISTS mesh_peer_addrs (env_id TEXT PRIMARY KEY REFERENCES peers(env_id) ON DELETE CASCADE, addr TEXT);").map_err(|e| e.to_string())?;
        let err = |e: &dyn std::fmt::Display| e.to_string();
        let peers = || -> Result<Vec<Value>, String> {
            let mut statement = c.prepare("SELECT p.env_id,p.peer_id,p.role,a.addr,t.received_at,t.snapshot,(SELECT COUNT(*) FROM dead_letters d WHERE d.target_env=p.env_id) FROM peers p LEFT JOIN mesh_peer_addrs a ON a.env_id=p.env_id LEFT JOIN telemetry_cache t ON t.env=p.env_id ORDER BY p.env_id").map_err(|e| err(&e))?;
            let rows = statement
                .query_map([], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, Option<String>>(3)?,
                        r.get::<_, Option<i64>>(4)?,
                        r.get::<_, Option<String>>(5)?,
                        r.get::<_, i64>(6)?,
                    ))
                })
                .map_err(|e| err(&e))?;
            let mut result = Vec::new();
            for row in rows {
                let (env, peer, role, addr, received, snapshot, dead) = row.map_err(|e| err(&e))?;
                let telemetry = snapshot
                    .map(|s| serde_json::from_str::<noko_mesh::rpc::NodeTelemetry>(&s))
                    .transpose()
                    .map_err(|e| err(&e))?;
                let age = received.map(|t| {
                    chrono::Utc::now()
                        .timestamp_millis()
                        .saturating_sub(t)
                        .max(0)
                });
                // Telemetry arrives every 15 seconds; apply heartbeat miss thresholds after that interval.
                let health = match age {
                    None => "unknown",
                    Some(ms) if ms < 25_000 => "online",
                    Some(ms) if ms < 35_000 => "suspected",
                    Some(_) => "offline",
                };
                result.push(json!({"env_id":env,"peer_id":peer,"role":role,"addr":addr,"health":health,"telemetry_age_ms":age,"active_drones":telemetry.map(|t|t.active_drones),"dead_letters":dead}));
            }
            Ok(result)
        };
        match self.action.as_str() {
            "init" => {
                let env = &self.opts["env-id"];
                let role = &self.opts["role"];
                let existing: Vec<(String, String)> = c
                    .prepare("SELECT role, env_id FROM mesh_config WHERE singleton=1")
                    .map_err(|e| err(&e))?
                    .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
                    .map_err(|e| err(&e))?
                    .collect::<Result<_, _>>()
                    .map_err(|e| err(&e))?;
                if existing.first().is_some_and(|(v, _)| v != role) && !self.reset {
                    return Err("changing mesh role requires --reset".into());
                }
                if existing.first().is_some_and(|(_, v)| v != env) && !self.reset {
                    return Err("changing mesh env-id requires --reset".into());
                }
                if self.reset {
                    let tx = c.unchecked_transaction().map_err(|e| err(&e))?;
                    tx.execute_batch("DELETE FROM mesh_peer_addrs; DELETE FROM peer_bindings; DELETE FROM peers; DELETE FROM telemetry_cache; DELETE FROM delegate_policy; DELETE FROM outbox; DELETE FROM dead_letters;").map_err(|e| err(&e))?;
                    tx.commit().map_err(|e| err(&e))?;
                }
                c.execute("INSERT INTO mesh_config VALUES(1,?1,?2,?3,?4) ON CONFLICT(singleton) DO UPDATE SET env_id=excluded.env_id,role=excluded.role,listen=excluded.listen,tailscale_socket=excluded.tailscale_socket", [Some(env.as_str()), Some(role.as_str()), self.opts.get("listen").map(String::as_str), Some(self.opts["tailscale-socket"].as_str())]).map_err(|e| err(&e))?;
            }
            "peer" => match self.args[0].as_str() {
                "add" => {
                    let (local, local_env): (String, String) = c
                        .query_row(
                            "SELECT role, env_id FROM mesh_config WHERE singleton=1",
                            [],
                            |r| Ok((r.get(0)?, r.get(1)?)),
                        )
                        .map_err(|_| "mesh is not initialized".to_owned())?;
                    if local == "main"
                        && self.opts["role"] == "sub"
                        && !self.opts.contains_key("addr")
                    {
                        return Err("a main node requires the sub address".into());
                    }
                    let local_role = if local == "main" {
                        NodeRole::Main
                    } else {
                        NodeRole::Sub
                    };
                    let store = noko_mesh::handshake::HandshakeStore::open(
                        &ctx.app_root,
                        local_role,
                        &local_env,
                    )
                    .map_err(|e| err(&e))?;
                    store
                        .enroll_peer(
                            &self.args[1],
                            &self.opts["peer-id"]
                                .parse()
                                .map_err(|e: noko_mesh::ids::InvalidId| err(&e))?,
                            role(&self.opts["role"]).map_err(|e| err(&e))?,
                        )
                        .map_err(|e| err(&e))?;
                    c.execute("INSERT INTO mesh_peer_addrs VALUES(?1,?2) ON CONFLICT(env_id) DO UPDATE SET addr=excluded.addr", [Some(self.args[1].as_str()), self.opts.get("addr").map(String::as_str)]).map_err(|e| err(&e))?;
                }
                "remove" => {
                    let tx = c.unchecked_transaction().map_err(|e| err(&e))?;
                    for statement in [
                        "DELETE FROM peer_bindings WHERE env_id=?1",
                        "DELETE FROM mesh_peer_addrs WHERE env_id=?1",
                        "DELETE FROM telemetry_cache WHERE env=?1",
                        "DELETE FROM delegate_policy WHERE env=?1",
                        "DELETE FROM peers WHERE env_id=?1",
                    ] {
                        tx.execute(statement, [&self.args[1]])
                            .map_err(|e| err(&e))?;
                    }
                    tx.commit().map_err(|e| err(&e))?;
                }
                _ => {
                    let rows = peers()?;
                    if self.opts.get("output").is_some_and(|value| value == "json") {
                        let mut value = json!({"peers": rows});
                        value.sort_all_objects();
                        println!("{value}");
                    } else {
                        for peer in rows {
                            println!("{}", peer);
                        }
                    }
                }
            },
            "delegate-policy" => {
                if self.args[0] == "set" {
                    let enrolled: bool = c
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM peers WHERE env_id=?1)",
                            [&self.args[1]],
                            |row| row.get(0),
                        )
                        .map_err(|e| err(&e))?;
                    if !enrolled {
                        return Err("node is not an enrolled peer".into());
                    }
                    let tags: Vec<String> = self.opts["allow-tags"]
                        .split(',')
                        .map(str::to_owned)
                        .collect();
                    let raw = serde_json::to_string(&tags).map_err(|e| err(&e))?;
                    c.execute("INSERT INTO delegate_policy VALUES(?1,?2) ON CONFLICT(env) DO UPDATE SET allow_tags=excluded.allow_tags", [&self.args[1], &raw]).map_err(|e| err(&e))?;
                } else {
                    let mut stmt = c
                        .prepare("SELECT allow_tags FROM delegate_policy WHERE env=?1")
                        .map_err(|e| err(&e))?;
                    let rows = stmt
                        .query_map([&self.args[1]], |r| r.get::<_, String>(0))
                        .map_err(|e| err(&e))?
                        .collect::<Result<Vec<_>, _>>()
                        .map_err(|e| err(&e))?;
                    let tags: Vec<String> =
                        serde_json::from_str(rows.first().map(String::as_str).unwrap_or("[]"))
                            .map_err(|e| err(&e))?;
                    println!("{}", tags.join(","));
                }
            }
            "nodes" => {
                let rows = peers()?;
                print_value(&Value::Array(rows), self.opts.get("output"), "nodes");
            }
            "telemetry" => {
                let mut stmt = c
                    .prepare("SELECT env,snapshot,received_at FROM telemetry_cache ORDER BY env")
                    .map_err(|e| err(&e))?;
                let rows = stmt
                    .query_map([], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, i64>(2)?,
                        ))
                    })
                    .map_err(|e| err(&e))?;
                let mut out = Vec::new();
                for row in rows {
                    let (env, raw, received) = row.map_err(|e| err(&e))?;
                    if self.args.first().is_some_and(|n| n != &env) {
                        continue;
                    }
                    let snapshot: noko_mesh::rpc::NodeTelemetry =
                        serde_json::from_str(&raw).map_err(|e| err(&e))?;
                    out.push(json!({"node":env,"received_at_ms":received,"telemetry":snapshot}));
                }
                print_value(&Value::Array(out), self.opts.get("output"), "telemetry");
            }
            _ => return Err("unknown mesh command".into()),
        }
        Ok(())
    }
}

fn print_value(value: &Value, output: Option<&String>, key: &str) {
    if output.is_some_and(|s| s == "json") {
        let mut value = json!({key: value});
        value.sort_all_objects();
        println!("{value}");
    } else if let Some(items) = value.as_array() {
        for item in items {
            let mut item = item.clone();
            item.sort_all_objects();
            println!("{item}");
        }
    }
}
