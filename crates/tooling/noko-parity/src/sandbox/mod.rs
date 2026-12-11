//! Isolation primitives for parity executions.
pub mod canary;
pub mod env;
pub mod home;
#[cfg(target_os = "linux")]
mod netguard_linux;
#[cfg(target_os = "macos")]
mod netguard_macos;

pub use home::IsolatedHome;

use crate::{Netguard, ParityCase, ParityError, Step};
use std::{path::Path, process::Command};

/// Construct a guarded command, or fail closed when no guard is available.
pub fn command(program: &Path, guard: &Netguard) -> Result<Command, ParityError> {
    if matches!(guard, Netguard::Product | Netguard::NestedSeatbelt) {
        return Ok(product_confined(program));
    }
    if *guard == Netguard::Proxy && !cfg!(target_os = "macos") {
        return Err(ParityError::Invalid(
            "inconclusive: proxy recorder requires a loopback-capable network guard".into(),
        ));
    }
    #[cfg(target_os = "macos")]
    {
        return netguard_macos::command(program);
    }
    #[cfg(target_os = "linux")]
    {
        return netguard_linux::command(program);
    }
    #[allow(unreachable_code)]
    Err(ParityError::Invalid(
        "inconclusive: network guard unavailable".into(),
    ))
}

/// `product` exists because Noko applies its own profile. The Riela reference
/// does not need that exemption, so it never runs with outbound network access.
pub fn guard_for(product: &str, guard: &Netguard) -> Netguard {
    match guard {
        Netguard::Product if product == "riela" => Netguard::Sandbox,
        other => other.clone(),
    }
}

/// Fail closed unless an unwrapped-for-both-products case is limited to the
/// product's own seatbelt around curl to a loopback mock.
pub fn admit(case: &ParityCase) -> Result<(), ParityError> {
    if case.netguard != Netguard::NestedSeatbelt {
        return Ok(());
    }
    // Every accepted curl flag is listed, so no argument can name another host.
    const FLAGS: [&str; 4] = ["--fail", "--silent", "--noproxy", ""];
    let confined = |step: &Step| match step {
        Step::FsSnapshot { .. } => true,
        Step::Cli { args, env, .. } => {
            let words: Vec<&str> = args.iter().map(String::as_str).collect();
            let curl = match words.as_slice() {
                [
                    "sandbox",
                    "run",
                    "--backend",
                    "seatbelt",
                    "--allow-network",
                    "--",
                    "/usr/bin/curl",
                    curl @ ..,
                ]
                | [
                    "sandbox",
                    "run",
                    "--backend",
                    "seatbelt",
                    "--",
                    "/usr/bin/curl",
                    curl @ ..,
                ] => curl,
                _ => return false,
            };
            env.is_empty()
                && curl.split_last().is_some_and(|(url, flags)| {
                    url.starts_with("${mock:") && flags.iter().all(|flag| FLAGS.contains(flag))
                })
        }
        _ => false,
    };
    if cfg!(target_os = "macos") && case.env.is_empty() && case.steps.iter().all(confined) {
        Ok(())
    } else {
        Err(ParityError::Invalid(
            "inconclusive: nested-seatbelt allows only seatbelt-confined curl to a loopback mock on macOS"
                .into(),
        ))
    }
}

/// `netguard = "product"`: no outer Seatbelt/namespace wrapper, because the
/// product applies its own confinement and macOS refuses a nested restrictive
/// profile. `env::configure` still clears the environment and points every
/// proxy variable at the loopback recording proxy, and the canary still runs.
fn product_confined(program: &Path) -> Command {
    Command::new(program)
}

#[cfg(test)]
mod product_tests {
    use super::*;

    #[test]
    fn product_guard_runs_unwrapped() {
        let command = command(Path::new("/usr/bin/true"), &Netguard::Product).expect("command");
        assert_eq!(command.get_program(), "/usr/bin/true");
        assert_eq!(command.get_args().count(), 0);
    }

    #[test]
    fn product_guard_never_leaves_the_reference_unconfined() {
        assert_eq!(guard_for("riela", &Netguard::Product), Netguard::Sandbox);
        assert_eq!(guard_for("noko", &Netguard::Product), Netguard::Product);
        assert_eq!(guard_for("riela", &Netguard::Proxy), Netguard::Proxy);
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn nested_seatbelt_admits_only_confined_loopback_curl() {
        let case = |args: &[&str]| -> ParityCase {
            serde_json::from_value(serde_json::json!({
                "id": "case", "products": ["noko", "riela"], "netguard": "nested-seatbelt",
                "steps": [{"kind": "cli", "args": args, "timeout_ms": 1}],
                "mocks": [], "normalize": [], "compare": []
            }))
            .expect("case")
        };
        let good = [
            "sandbox",
            "run",
            "--backend",
            "seatbelt",
            "--",
            "/usr/bin/curl",
            "--silent",
            "${mock:egress}/probe",
        ];
        let mut networked = good.to_vec();
        networked.insert(4, "--allow-network");
        assert!(admit(&case(&networked)).is_ok());
        assert!(admit(&case(&good)).is_ok());
        let mut external = good.to_vec();
        external.insert(7, "http://192.0.2.1/");
        assert!(admit(&case(&external)).is_err());
        let mut other = good.to_vec();
        other[5] = "/bin/sh";
        assert!(admit(&case(&other)).is_err());
        assert!(admit(&case(&["serve"])).is_err());
    }

    #[test]
    fn product_guard_parses_from_case_json() {
        let guard: Netguard = serde_json::from_str("\"product\"").expect("parse");
        assert_eq!(guard, Netguard::Product);
    }
}
