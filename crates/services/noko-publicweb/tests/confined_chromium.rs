#![cfg(any(target_os = "linux", target_os = "macos"))]

use std::{
    env, fs, future::Future, os::unix::fs::DirBuilderExt, path::PathBuf, pin::Pin, sync::Mutex,
    time::Duration,
};

use hyper::{HeaderMap, header};
#[cfg(target_os = "linux")]
use noko_publicweb::reader::{PublicWebRequest, ReaderError, ReaderMode, read};
use noko_publicweb::{
    browser::{BrowserBridge, ConfinedBrowserBridge, GuardedFetch, Mediator},
    transport::{FetchBudget, FetchError, FetchOptions, FetchResponse, Method},
};
use tokio_util::sync::CancellationToken;

const PAGE: &str = "https://chromium-fixture.invalid/";
const FINAL: &str = "https://redirected-fixture.invalid/directory/page#section";
const SCRIPT: &str = "https://redirected-fixture.invalid/directory/application.js";

#[derive(Default)]
struct SyntheticFetch(Mutex<Vec<String>>);

impl GuardedFetch for SyntheticFetch {
    fn terminal_fixture_only(&self) -> bool {
        true
    }

    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a FetchOptions<'a>,
        cancel: &'a CancellationToken,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async move {
            self.0.lock().unwrap().push(url.to_owned());
            if cancel.is_cancelled() || options.method != Method::Get {
                return Err(FetchError::InvalidOptions);
            }
            let (content_type, body) = match url {
                PAGE => (
                    "text/html",
                    r#"<!DOCTYPE html><head><title>Fixture</title><link rel="icon" href="data:,"></head><body><p id="result">unrendered fixture</p><a href="story"></a><img src="/blocked.png"><script src="application.js"></script></body>"#,
                ),
                SCRIPT => (
                    "text/javascript",
                    "document.querySelector('#result').textContent = document.cookie ? 'cookie leaked' : location.href + ' | ' + document.currentScript.src;",
                ),
                _ => return Err(FetchError::PatternMismatch),
            };
            if url == PAGE {
                self.0.lock().unwrap().push(FINAL.to_owned());
                budget.requests_remaining = budget
                    .requests_remaining
                    .checked_sub(1)
                    .ok_or(FetchError::BudgetExceeded)?;
            }
            budget.requests_remaining = budget
                .requests_remaining
                .checked_sub(1)
                .ok_or(FetchError::BudgetExceeded)?;
            budget.bytes_remaining = budget
                .bytes_remaining
                .checked_sub(body.len())
                .ok_or(FetchError::BudgetExceeded)?;
            let mut headers = HeaderMap::new();
            headers.insert(header::CONTENT_TYPE, content_type.parse().unwrap());
            headers.insert(header::SET_COOKIE, "fixture=discard".parse().unwrap());
            Ok(FetchResponse {
                status: 200,
                url: if url == PAGE { FINAL } else { url }.to_owned(),
                headers,
                body: body.as_bytes().to_vec(),
            })
        })
    }
}

fn required_path(key: &'static str) -> PathBuf {
    let path = env::var_os(key).unwrap_or_else(|| panic!("set {key} to run this test"));
    fs::canonicalize(path).unwrap_or_else(|_| panic!("cannot resolve {key}"))
}

fn browser_fixture(case: &str) -> (ConfinedBrowserBridge, PathBuf) {
    let python = required_path("NOKO_TEST_PLAYWRIGHT_PYTHON");
    let environment = required_path("NOKO_TEST_PLAYWRIGHT_VENV");
    let base_python = required_path("NOKO_TEST_PLAYWRIGHT_PYTHON_BASE");
    let chromium_cache = required_path("NOKO_TEST_PLAYWRIGHT_BROWSERS");
    assert!(
        python.starts_with(&environment),
        "use a copied venv interpreter"
    );
    let root = env::temp_dir().canonicalize().unwrap().join(format!(
        "noko-confined-chromium-{case}-{}",
        std::process::id()
    ));
    fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
    let stage_parent = root.join("stages");
    let app_root = root.join("app");
    let owner_home = root.join("owner");
    for dir in [&stage_parent, &app_root, &owner_home] {
        fs::DirBuilder::new().mode(0o700).create(dir).unwrap();
    }
    (
        ConfinedBrowserBridge {
            python,
            dependency_roots: vec![environment, base_python],
            chromium_cache,
            stage_parent,
            app_root,
            owner_home,
        },
        root,
    )
}

#[tokio::test]
#[ignore = "requires an installed Playwright runtime, matching Chromium cache and supported confinement"]
async fn confined_chromium_renders_only_synthetic_responses() {
    let (bridge, root) = browser_fixture("render");
    let fetch = SyntheticFetch::default();
    let cancel = CancellationToken::new();
    let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(20), &cancel);
    let text = bridge
        .render(PAGE, Duration::ZERO, 256, &mut mediator)
        .await
        .expect("the actual confined Playwright bridge must render and shut down cleanly");
    assert_eq!(text, format!("{FINAL} | {SCRIPT}"));
    assert_eq!(*fetch.0.lock().unwrap(), [PAGE, FINAL, SCRIPT]);
    assert_eq!(fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
    fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
#[ignore = "requires an installed Playwright runtime, matching Chromium cache and supported confinement"]
async fn confined_chromium_projects_synthetic_page() {
    let (bridge, root) = browser_fixture("projection");
    let fetch = SyntheticFetch::default();
    let cancel = CancellationToken::new();
    let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(20), &cancel);
    let page = bridge
        .render_page(PAGE, Duration::ZERO, 256, &mut mediator)
        .await
        .expect("the actual confined bridge must project and shut down cleanly");
    assert_eq!(page.url, FINAL);
    assert_eq!(page.title, "Fixture");
    assert_eq!(page.text.trim(), format!("{FINAL} | {SCRIPT}"));
    assert_eq!(
        page.links,
        ["https://redirected-fixture.invalid/directory/story"]
    );
    assert_eq!(*fetch.0.lock().unwrap(), [PAGE, FINAL, SCRIPT]);
    assert_eq!(fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
    fs::remove_dir_all(root).unwrap();
}

#[cfg(target_os = "linux")]
#[derive(Default)]
struct BlockingFetch {
    delegate: SyntheticFetch,
    script_started: tokio::sync::Notify,
}

#[cfg(target_os = "linux")]
impl GuardedFetch for BlockingFetch {
    fn terminal_fixture_only(&self) -> bool {
        true
    }

    fn fetch<'a>(
        &'a self,
        url: &'a str,
        options: &'a FetchOptions<'a>,
        cancel: &'a CancellationToken,
        budget: &'a mut FetchBudget,
    ) -> Pin<Box<dyn Future<Output = Result<FetchResponse, FetchError>> + Send + 'a>> {
        Box::pin(async move {
            if url == SCRIPT {
                self.script_started.notify_one();
                cancel.cancelled().await;
                return Err(FetchError::InvalidOptions);
            }
            self.delegate.fetch(url, options, cancel, budget).await
        })
    }
}

#[cfg(target_os = "linux")]
fn parse_process_identity(stat: &str) -> std::io::Result<(u32, u64)> {
    let invalid = || std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid process stat");
    let fields: Vec<_> = stat
        .rsplit_once(") ")
        .ok_or_else(invalid)?
        .1
        .split_whitespace()
        .collect();
    let parent = fields
        .get(1)
        .ok_or_else(invalid)?
        .parse()
        .map_err(|_| invalid())?;
    let start = fields
        .get(19)
        .ok_or_else(invalid)?
        .parse()
        .map_err(|_| invalid())?;
    Ok((parent, start))
}

#[cfg(target_os = "linux")]
fn process_identity(pid: u32) -> std::io::Result<Option<(u32, u64)>> {
    match fs::read_to_string(format!("/proc/{pid}/stat")) {
        Ok(stat) => parse_process_identity(&stat).map(Some),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

#[cfg(target_os = "linux")]
fn process_exited(
    observation: std::io::Result<Option<(u32, u64)>>,
    start: u64,
) -> std::io::Result<bool> {
    Ok(observation?.is_none_or(|(_, current)| current != start))
}

#[cfg(target_os = "linux")]
#[test]
fn cleanup_inspection_errors_are_inconclusive() {
    let denied = Err(std::io::Error::from(std::io::ErrorKind::PermissionDenied));
    assert_eq!(
        process_exited(denied, 42).unwrap_err().kind(),
        std::io::ErrorKind::PermissionDenied
    );
    assert_eq!(
        process_exited(parse_process_identity("malformed").map(Some), 42)
            .unwrap_err()
            .kind(),
        std::io::ErrorKind::InvalidData
    );
    assert!(process_exited(Ok(None), 42).unwrap());
    assert!(process_exited(Ok(Some((1, 43))), 42).unwrap());
    assert!(!process_exited(Ok(Some((1, 42))), 42).unwrap());
}

#[cfg(target_os = "linux")]
fn chromium_processes(stage_parent: &std::path::Path) -> Vec<(u32, u64)> {
    let marker = stage_parent.to_str().unwrap().as_bytes();
    let mut processes = Vec::new();
    for entry in fs::read_dir("/proc").unwrap().flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|name| name.parse::<u32>().ok())
        else {
            continue;
        };
        let Ok(Some((parent, start))) = process_identity(pid) else {
            continue;
        };
        let command = fs::read(entry.path().join("cmdline")).unwrap_or_default();
        let browser = command.windows(marker.len()).any(|part| part == marker)
            && command
                .windows(b"chrome-headless-shell".len())
                .any(|part| part == b"chrome-headless-shell");
        processes.push((pid, parent, start, browser));
    }
    let mut selected: Vec<_> = processes
        .iter()
        .filter(|process| process.3)
        .map(|process| process.0)
        .collect();
    assert!(
        !selected.is_empty(),
        "actual Chromium browser must be running before cancellation"
    );
    loop {
        let children: Vec<_> = processes
            .iter()
            .filter(|process| selected.contains(&process.1) && !selected.contains(&process.0))
            .map(|process| process.0)
            .collect();
        if children.is_empty() {
            break;
        }
        selected.extend(children);
    }
    processes
        .into_iter()
        .filter(|process| selected.contains(&process.0))
        .map(|process| (process.0, process.2))
        .collect()
}

#[cfg(target_os = "linux")]
fn outer_namespace_init(mut pid: u32) -> std::io::Result<(u32, u64, fs::File)> {
    use std::os::unix::fs::MetadataExt;
    let host = fs::metadata("/proc/self/ns/pid")?;
    let host_id = (host.dev(), host.ino());
    let mut init = None;
    loop {
        let (parent, start) = process_identity(pid)?.ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::NotFound, "fixture ancestor disappeared")
        })?;
        let namespace = fs::File::open(format!("/proc/{pid}/ns/pid"))?;
        let metadata = namespace.metadata()?;
        if (metadata.dev(), metadata.ino()) == host_id {
            break;
        }
        let status = fs::read_to_string(format!("/proc/{pid}/status"))?;
        let nspid = status
            .lines()
            .find_map(|line| line.strip_prefix("NSpid:"))
            .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidData, "missing NSpid"))?;
        let values: Vec<u32> = nspid
            .split_whitespace()
            .map(str::parse)
            .collect::<Result<_, _>>()
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid NSpid"))?;
        if values.last() == Some(&1) {
            init = Some((pid, start, namespace));
        }
        if parent == 0 || parent == pid {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "invalid ancestor chain",
            ));
        }
        pid = parent;
    }
    let (pid, start, namespace) = init.ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "sandbox PID namespace init not found",
        )
    })?;
    if process_identity(pid)?.is_none_or(|(_, current)| current != start) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "sandbox init changed during inspection",
        ));
    }
    Ok((pid, start, namespace))
}

#[cfg(target_os = "linux")]
#[tokio::test]
#[ignore = "requires an installed Playwright runtime, matching Chromium cache and supported confinement"]
async fn confined_chromium_cancellation_reaps_observed_descendants() {
    let (bridge, root) = browser_fixture("bridge-cancel");
    let fetch = BlockingFetch::default();
    let cancel = CancellationToken::new();
    let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(30), &cancel);
    let render = bridge.render_page(PAGE, Duration::ZERO, 100, &mut mediator);
    tokio::pin!(render);
    let observed = tokio::select! {
        biased;
        result = &mut render => panic!("bridge returned before Chromium reached the script: {result:?}"),
        observed = observe_blocked_chromium(&fetch, &bridge.stage_parent, Duration::from_secs(20)) => observed,
    };
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(3), render)
        .await
        .expect("bridge must finish cancellation within its cleanup grace");
    assert!(result.is_err());
    observed.assert_reaped(&bridge.stage_parent).await;
    fs::remove_dir_all(root).unwrap();
}

#[cfg(target_os = "linux")]
struct ObservedChromium {
    identities: Vec<(u32, u64)>,
    init_pid: u32,
    init_start: u64,
    _namespace: fs::File,
    stage: PathBuf,
}

#[cfg(target_os = "linux")]
async fn observe_blocked_chromium(
    fetch: &BlockingFetch,
    stage_parent: &std::path::Path,
    wait: Duration,
) -> ObservedChromium {
    tokio::time::timeout(wait, fetch.script_started.notified())
        .await
        .expect("Chromium must request the script before interruption");
    let stages: Vec<_> = fs::read_dir(stage_parent)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    let [stage] = stages.as_slice() else {
        panic!("exactly one real browser stage must be active: {stages:?}");
    };
    assert!(stage.join("bridge.py").is_file());
    let identities = chromium_processes(stage);
    assert!(identities.len() > 1, "must observe Chromium descendants");
    let (selected_pid, selected_start) = identities[0];
    let require_same_process = || {
        assert_eq!(
            process_identity(selected_pid)
                .expect("selected Chromium inspection must be conclusive")
                .map(|(_, start)| start),
            Some(selected_start)
        );
    };
    require_same_process();
    let (init_pid, init_start, namespace) = outer_namespace_init(selected_pid)
        .expect("must pin the live outer sandbox PID namespace init");
    require_same_process();
    assert!(!process_exited(process_identity(init_pid), init_start).unwrap());
    ObservedChromium {
        identities,
        init_pid,
        init_start,
        _namespace: namespace,
        stage: stage.clone(),
    }
}

#[cfg(target_os = "linux")]
impl ObservedChromium {
    async fn assert_reaped(&self, stage_parent: &std::path::Path) {
        tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                // Hold the outer namespace descriptor across interruption and verification.
                let init_exited = process_exited(process_identity(self.init_pid), self.init_start)
                    .expect("sandbox init inspection must be conclusive");
                let observed_exited = self.identities.iter().all(|(pid, start)| {
                    process_exited(process_identity(*pid), *start)
                        .expect("Chromium process inspection must be conclusive")
                });
                if init_exited && observed_exited {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        })
        .await
        .expect("sandbox PID namespace init and observed Chromium processes must exit");
        assert_eq!(
            fs::symlink_metadata(&self.stage).unwrap_err().kind(),
            std::io::ErrorKind::NotFound,
            "verified namespace exit must retire the original stage"
        );
        assert_eq!(
            fs::read_dir(stage_parent).unwrap().count(),
            0,
            "no browser stage may remain after verified exit"
        );
    }
}

#[cfg(target_os = "linux")]
enum ReaderInterruption {
    Cancellation,
    Deadline,
}

#[cfg(target_os = "linux")]
async fn assert_public_reader_interruption(interruption: ReaderInterruption) {
    use tokio::time::Instant;

    let (case, timeout, expected) = match interruption {
        ReaderInterruption::Cancellation => (
            "reader-cancel",
            Duration::from_secs(30),
            ReaderError::Fetch(FetchError::Cancelled),
        ),
        ReaderInterruption::Deadline => (
            "reader-deadline",
            Duration::from_secs(8),
            ReaderError::Deadline,
        ),
    };
    let (bridge, root) = browser_fixture(case);
    let fetch = BlockingFetch::default();
    let cancel = CancellationToken::new();
    let mut request = PublicWebRequest::new(PAGE.parse().unwrap());
    request.mode = ReaderMode::Browser;
    request.wait = Duration::ZERO;
    request.timeout = timeout;

    let start = Instant::now();
    let render = read(&fetch, &bridge, &request, &cancel);
    tokio::pin!(render);
    let observed = tokio::select! {
        biased;
        result = &mut render => panic!("reader returned before Chromium reached the script: {:?}", result.err()),
        observed = observe_blocked_chromium(&fetch, &bridge.stage_parent, timeout - Duration::from_secs(1)) => observed,
    };
    assert!(
        start.elapsed() < timeout,
        "Chromium must be pinned before the reader deadline"
    );
    let completion_deadline = if matches!(interruption, ReaderInterruption::Cancellation) {
        cancel.cancel();
        Instant::now() + Duration::from_secs(3)
    } else {
        start + timeout + Duration::from_secs(3)
    };
    let result = tokio::time::timeout_at(completion_deadline, render)
        .await
        .expect("reader must finish interruption within its cleanup grace");
    assert_eq!(result.err(), Some(expected));
    if matches!(interruption, ReaderInterruption::Deadline) {
        assert!(start.elapsed() >= timeout);
        assert!(
            !cancel.is_cancelled(),
            "deadline must not cancel the caller token"
        );
    }
    assert_eq!(*fetch.delegate.0.lock().unwrap(), [PAGE, FINAL]);
    observed.assert_reaped(&bridge.stage_parent).await;
    fs::remove_dir_all(root).unwrap();
}

#[cfg(target_os = "linux")]
#[tokio::test]
#[ignore = "requires an installed Playwright runtime, matching Chromium cache and supported confinement"]
async fn public_reader_cancellation_reaps_confined_chromium() {
    assert_public_reader_interruption(ReaderInterruption::Cancellation).await;
}

#[cfg(target_os = "linux")]
#[tokio::test]
#[ignore = "requires an installed Playwright runtime, matching Chromium cache and supported confinement"]
async fn public_reader_deadline_reaps_confined_chromium() {
    assert_public_reader_interruption(ReaderInterruption::Deadline).await;
}
