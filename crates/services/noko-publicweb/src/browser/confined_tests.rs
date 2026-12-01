use super::*;
#[cfg(unix)]
#[tokio::test]
async fn durable_stage_admission_reuses_only_verified_retirement() {
    let (bridge, root) = fixture_bridge("");
    let cancel = tokio_util::sync::CancellationToken::new();
    let deadline = || Instant::now() + Duration::from_secs(3);
    let first = StageLifecycle::reserve(&bridge, &cancel, deadline())
        .await
        .unwrap();
    let second = StageLifecycle::reserve(&bridge, &cancel, deadline())
        .await
        .unwrap();
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 2);
    retire_stage(first, deadline()).await.unwrap();
    retire_stage(second, deadline()).await.unwrap();
    let mut abandoned = StageLifecycle::reserve(&bridge, &cancel, deadline())
        .await
        .unwrap();
    abandoned.unlaunched = false;
    drop(abandoned);
    for _ in 0..3 {
        let healthy = StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .unwrap();
        retire_stage(healthy, deadline()).await.unwrap();
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
    }
    std::fs::remove_dir_all(root).unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn expired_cancelled_and_invalid_parent_do_not_fence() {
    use std::os::unix::fs::PermissionsExt;
    let (bridge, root) = fixture_bridge("");
    let cancel = tokio_util::sync::CancellationToken::new();
    assert!(
        StageLifecycle::reserve(&bridge, &cancel, Instant::now())
            .await
            .is_err()
    );
    cancel.cancel();
    assert!(
        StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(2))
            .await
            .is_err()
    );
    let cancel = tokio_util::sync::CancellationToken::new();
    std::fs::set_permissions(&bridge.stage_parent, std::fs::Permissions::from_mode(0o777)).unwrap();
    assert!(
        StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(2))
            .await
            .is_err()
    );
    std::fs::set_permissions(&bridge.stage_parent, std::fs::Permissions::from_mode(0o700)).unwrap();
    let lifecycle =
        StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(2))
            .await
            .unwrap();
    drop(lifecycle);
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
    std::fs::remove_dir_all(root).unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn classified_failures_preserve_exact_capacity() {
    let (mut bridge, root) = fixture_bridge("");
    let cancel = tokio_util::sync::CancellationToken::new();
    let deadline = || Instant::now() + Duration::from_secs(3);
    bridge.stage_failure = Some(false);
    assert!(
        StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .is_err()
    );
    assert!(
        StageLifecycle::reserve(&bridge, &cancel, Instant::now())
            .await
            .is_err()
    );
    cancel.cancel();
    assert!(
        StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .is_err()
    );
    let cancel = tokio_util::sync::CancellationToken::new();
    bridge.stage_failure = None;
    let mut expired = StageLifecycle::reserve(&bridge, &cancel, deadline())
        .await
        .unwrap();
    assert!(expired.mark_launching(&cancel, Instant::now()).is_err());
    drop(expired);
    let mut cancelled = StageLifecycle::reserve(&bridge, &cancel, deadline())
        .await
        .unwrap();
    let ready_cancel = tokio_util::sync::CancellationToken::new();
    ready_cancel.cancel();
    assert!(cancelled.mark_launching(&ready_cancel, deadline()).is_err());
    drop(cancelled);
    let mut leases = Vec::new();
    for _ in 0..8 {
        leases.push(
            StageLifecycle::reserve(&bridge, &cancel, deadline())
                .await
                .unwrap(),
        );
    }
    for lease in leases {
        retire_stage(lease, deadline()).await.unwrap();
    }
    bridge.stage_failure = Some(true);
    assert!(
        StageLifecycle::reserve(&bridge, &cancel, deadline())
            .await
            .is_err()
    );
    bridge.stage_failure = None;
    let mut leases = Vec::new();
    for _ in 0..7 {
        leases.push(
            StageLifecycle::reserve(&bridge, &cancel, deadline())
                .await
                .unwrap(),
        );
    }
    assert!(
        StageLifecycle::reserve(
            &bridge,
            &cancel,
            Instant::now() + Duration::from_millis(100)
        )
        .await
        .is_err()
    );
    for lease in leases {
        retire_stage(lease, deadline()).await.unwrap();
    }
    let again = StageLifecycle::reserve(&bridge, &cancel, deadline())
        .await
        .unwrap();
    retire_stage(again, deadline()).await.unwrap();
    std::fs::remove_dir_all(root).unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn dropped_render_keeps_durable_stage_charge() {
    let (bridge, root) = fixture_bridge(HELD_CHILD_FIXTURE);
    let cancel = tokio_util::sync::CancellationToken::new();
    let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(20), &cancel);
    let mut render = bridge.render("https://example.test/", Duration::ZERO, 100, &mut mediator);
    let child = tokio::select! {
        _ = &mut render => panic!("render finished before drop"),
        child = wait_for_held_child(&bridge.stage_parent) => child,
    };
    drop(render);
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
    let mut healthy = Vec::new();
    for _ in 1..STAGE_CAPACITY {
        healthy.push(
            StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(3))
                .await
                .unwrap(),
        );
    }
    assert!(
        StageLifecycle::reserve(
            &bridge,
            &cancel,
            Instant::now() + Duration::from_millis(100)
        )
        .await
        .is_err()
    );
    release_held_child(&child).await;
    for lifecycle in healthy {
        retire_stage(lifecycle, Instant::now() + Duration::from_secs(3))
            .await
            .unwrap();
    }
    std::fs::remove_dir_all(root).unwrap();
}

#[cfg(unix)]
const HELD_CHILD_FIXTURE: &str = r"
import fcntl
import os
import pathlib
import sys
import time

if not sys.stdin.readline():
    raise RuntimeError('bridge config was not sent')
stage = pathlib.Path(__file__).parent
lock = (stage / 'fixture-child.lock').open('xb')
fcntl.flock(lock, fcntl.LOCK_EX)
(stage / 'fixture-child.ready').touch(exist_ok=False)
deadline = time.monotonic() + 30
while not (stage / 'fixture-child.release').exists() and time.monotonic() < deadline:
    time.sleep(0.01)
os._exit(0)
";

#[cfg(unix)]
async fn wait_for_held_child(stage_parent: &std::path::Path) -> PathBuf {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            for entry in std::fs::read_dir(stage_parent).unwrap() {
                let stage = entry.unwrap().path();
                if stage.join("fixture-child.ready").is_file() {
                    let lock = std::fs::File::open(stage.join("fixture-child.lock")).unwrap();
                    assert!(matches!(
                        lock.try_lock(),
                        Err(std::fs::TryLockError::WouldBlock)
                    ));
                    return stage;
                }
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("fixture child must acknowledge the bridge config")
}

#[cfg(unix)]
async fn release_held_child(stage: &std::path::Path) {
    std::fs::write(stage.join("fixture-child.release"), []).unwrap();
    let lock = std::fs::File::open(stage.join("fixture-child.lock")).unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            // The fixture holds this descriptor until exit and never spawns another process.
            match lock.try_lock() {
                Ok(()) => return,
                Err(std::fs::TryLockError::WouldBlock) => {}
                Err(error) => panic!("cannot check fixture child exit: {error}"),
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("fixture child must release its exit lock");
}

#[tokio::test]
async fn framed_output_is_bounded_and_requires_newline() {
    let mut valid = tokio::io::BufReader::new(&b"{\"result\":\"ok\"}\n"[..]);
    let bytes = read_frame(&mut valid).await.unwrap();
    assert!(
        matches!(serde_json::from_slice::<Frame>(&bytes), Ok(Frame::Result { result }) if result == "ok")
    );
    let large = vec![b'x'; MAX_FRAME + 1];
    let mut oversized = tokio::io::BufReader::new(large.as_slice());
    assert!(read_frame(&mut oversized).await.is_err());
    let mut truncated = tokio::io::BufReader::new(&b"{\"result\":\"ok\"}"[..]);
    assert!(read_frame(&mut truncated).await.is_err());
}
#[cfg(unix)]
struct FakeFetch;
#[cfg(unix)]
struct FakeHop;
#[cfg(unix)]
impl super::super::BrowserHopSession for FakeHop {
    fn start<'a>(
        &'a mut self,
        _: &'a str,
        budget: &'a mut crate::transport::FetchBudget,
    ) -> Pin<
        Box<
            dyn Future<Output = Result<crate::transport::GuardedHop, crate::transport::FetchError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            budget.requests_remaining -= 1;
            budget.bytes_remaining -= 4;
            Ok(crate::transport::GuardedHop::Terminal(
                crate::transport::FetchResponse {
                    status: 200,
                    url: "https://example.test/#section".into(),
                    headers: hyper::HeaderMap::new(),
                    body: b"safe".to_vec(),
                },
            ))
        })
    }
    fn advance<'a>(
        &'a mut self,
        _: crate::transport::HopContinuation,
        _: &'a mut crate::transport::FetchBudget,
    ) -> Pin<
        Box<
            dyn Future<Output = Result<crate::transport::GuardedHop, crate::transport::FetchError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async { Err(crate::transport::FetchError::InvalidRedirect) })
    }
}
#[cfg(unix)]
impl GuardedFetch for FakeFetch {
    fn hop_session<'a>(
        &'a self,
        _: crate::transport::FetchOptions<'a>,
        _: &'a tokio_util::sync::CancellationToken,
    ) -> Result<Box<dyn super::super::BrowserHopSession + Send + 'a>, crate::transport::FetchError>
    {
        Ok(Box::new(FakeHop))
    }

    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a crate::transport::FetchOptions<'a>,
        _: &'a tokio_util::sync::CancellationToken,
        budget: &'a mut crate::transport::FetchBudget,
    ) -> Pin<
        Box<
            dyn Future<
                    Output = Result<crate::transport::FetchResponse, crate::transport::FetchError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            budget.requests_remaining -= 1;
            budget.bytes_remaining -= 4;
            let mut headers = hyper::HeaderMap::new();
            headers.insert(hyper::header::SET_COOKIE, "private=value".parse().unwrap());
            Ok(crate::transport::FetchResponse {
                status: 200,
                url: "https://example.test/#section".into(),
                headers,
                body: b"safe".to_vec(),
            })
        })
    }
}
#[cfg(unix)]
fn fixture_bridge(script: &'static str) -> (ConfinedBrowserBridge, PathBuf) {
    use std::{
        os::unix::fs::DirBuilderExt,
        sync::atomic::{AtomicU64, Ordering},
    };
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let root = std::env::temp_dir().join(format!(
        "noko-bridge-test-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::DirBuilder::new()
        .mode(0o700)
        .create(&root)
        .unwrap();
    std::fs::create_dir(root.join("stages")).unwrap();
    std::fs::create_dir(root.join("app")).unwrap();
    let bridge = ConfinedBrowserBridge {
        python: PathBuf::from("/usr/bin/python3"),
        dependency_roots: vec![],
        chromium_cache: root.clone(),
        stage_parent: root.join("stages"),
        app_root: root.join("app"),
        owner_home: root.clone(),
        fixture: Some(script),
        stage_failure: None,
        #[cfg(not(target_os = "linux"))]
        fixture_needs_witness: false,
    };
    (bridge, root)
}
#[cfg(all(unix, not(target_os = "linux")))]
#[tokio::test]
async fn successful_host_exit_without_witness_retains_stage_and_capacity() {
    let script = "import json,sys\nc=json.loads(sys.stdin.readline())\nprint(json.dumps({'url':c['url'].split('#')[0],'method':'GET','resource_type':'document','main_navigation':True,'target_id':'root','request_id':'1','redirected_request_id':None,'frame_id':'root'}),flush=True)\nassert json.loads(sys.stdin.readline())['ok']\nprint(json.dumps({'result':'ok'}),flush=True)\n";
    let (mut bridge, root) = fixture_bridge(script);
    let cancel = tokio_util::sync::CancellationToken::new();
    let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
    assert_eq!(
        bridge
            .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await,
        Ok("ok".to_owned())
    );
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
    bridge.fixture_needs_witness = true;
    let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
    assert_eq!(
        bridge
            .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await,
        Err(BrowserError::Failed)
    );
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
    let mut leases = Vec::new();
    for _ in 1..STAGE_CAPACITY {
        leases.push(
            StageLifecycle::reserve(&bridge, &cancel, Instant::now() + Duration::from_secs(3))
                .await
                .unwrap(),
        );
    }
    assert!(
        StageLifecycle::reserve(
            &bridge,
            &cancel,
            Instant::now() + Duration::from_millis(100)
        )
        .await
        .is_err()
    );
    for lease in leases {
        retire_stage(lease, Instant::now() + Duration::from_secs(3))
            .await
            .unwrap();
    }
    std::fs::remove_dir_all(root).unwrap();
}
#[cfg(unix)]
#[tokio::test]
async fn concrete_bridge_mediates_fixture_and_cleans_stage() {
    let script = "import json,sys,base64\nconfig=json.loads(sys.stdin.readline())\nprint(json.dumps({'url':config['url'].split('#')[0],'method':'GET','resource_type':'document','main_navigation':True,'target_id':'root','request_id':'1','redirected_request_id':None,'frame_id':'root'}),flush=True)\nr=json.loads(sys.stdin.readline())\nassert r['ok'] and 'set-cookie' not in r['headers']\nprint(json.dumps({'result':base64.b64decode(r['body']).decode()}),flush=True)\n";
    let (bridge, root) = fixture_bridge(script);
    let cancel = tokio_util::sync::CancellationToken::new();
    let fetch = FakeFetch;
    let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(5), &cancel);
    let result = bridge
        .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
        .await
        .unwrap();
    assert_eq!(result, "safe");
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
    std::fs::remove_dir_all(root).unwrap();
}
#[cfg(unix)]
#[tokio::test]
async fn initial_response_is_reserved_for_exact_main_frame_without_fragment() {
    let script = "import json,sys\nc=json.loads(sys.stdin.readline())\nu=c['url'].split('#')[0]\nassert c['url'].endswith('#section')\nfor i,main in enumerate((False, True, True)):\n print(json.dumps({'url':u,'method':'GET','resource_type':'document','main_navigation':main,'target_id':'root','request_id':str(i),'redirected_request_id':None,'frame_id':'root'}),flush=True)\n assert json.loads(sys.stdin.readline())['ok']\nprint(json.dumps({'result':'ok'}),flush=True)\n";
    let (bridge, root) = fixture_bridge(script);
    let cancel = tokio_util::sync::CancellationToken::new();
    let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
    assert_eq!(
        bridge
            .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await
            .unwrap(),
        "ok"
    );
    assert_eq!(
        mediator.budget.requests_remaining,
        super::super::MAX_REQUESTS - 3
    );
    std::fs::remove_dir_all(root).unwrap();
}
#[cfg(unix)]
#[tokio::test]
async fn cancellation_retains_stage_without_verified_browser_close() {
    let (bridge, root) = fixture_bridge(HELD_CHILD_FIXTURE);
    let cancel = tokio_util::sync::CancellationToken::new();
    let fetch = FakeFetch;
    let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(20), &cancel);
    let mut render = bridge.render("https://example.test/", Duration::ZERO, 100, &mut mediator);
    let child = tokio::select! {
        _ = &mut render => panic!("render finished before cancellation"),
        child = wait_for_held_child(&bridge.stage_parent) => child,
    };
    cancel.cancel();
    let result = tokio::time::timeout(Duration::from_secs(3), render)
        .await
        .expect("bridge must finish cancellation within its cleanup grace");
    assert_eq!(result, Err(BrowserError::Failed));
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
    release_held_child(&child).await;
    std::fs::remove_dir_all(root).unwrap();
}
#[cfg(unix)]
#[tokio::test]
async fn terminal_frame_requires_natural_success_and_eof() {
    for script in [
        "import sys\nsys.stdin.readline()\nprint('{\"result\":\"premature\"}')\nsys.exit(1)\n",
        "import sys\nsys.stdin.readline()\nprint('{\"result\":\"premature\"}')\nprint('trailing output')\n",
        "import sys,time\nsys.stdin.readline()\nprint('{\"result\":\"premature\"}')\ntime.sleep(10)\n",
    ] {
        let (bridge, root) = fixture_bridge(script);
        let cancel = tokio_util::sync::CancellationToken::new();
        let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
        let result = bridge
            .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await;
        assert_eq!(result, Err(BrowserError::Failed));
        assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 1);
        std::fs::remove_dir_all(root).unwrap();
    }
}
#[cfg(unix)]
#[tokio::test]
async fn failed_launch_cleans_stage_and_fails_closed() {
    let (mut bridge, root) = fixture_bridge("");
    bridge.fixture = None;
    bridge.python = root.join("missing-python");
    let cancel = tokio_util::sync::CancellationToken::new();
    let fetch = FakeFetch;
    let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(5), &cancel);
    assert!(
        bridge
            .render("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await
            .is_err()
    );
    assert_eq!(std::fs::read_dir(&bridge.stage_parent).unwrap().count(), 0);
    std::fs::remove_dir_all(root).unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn hop_identity_is_single_use_and_unknown_predecessor_fails_closed() {
    use super::super::hops::HopRequest;
    let cancel = tokio_util::sync::CancellationToken::new();
    let mut mediator = Mediator::new(&FakeFetch, &[], None, Duration::from_secs(5), &cancel);
    let request = |id, predecessor| HopRequest {
        route: RouteRequest {
            url: "https://example.test/",
            method: "GET",
            resource_type: "script",
        },
        target: "target",
        id,
        predecessor,
        frame: "frame",
    };
    assert!(mediator.route_hop(request("one", None)).await.is_ok());
    let remaining = mediator.budget.requests_remaining;
    assert!(
        mediator
            .route_hop(request("two", Some("wrong")))
            .await
            .is_err()
    );
    assert_eq!(mediator.budget.requests_remaining, remaining);
    assert!(mediator.route_hop(request("three", None)).await.is_err());
}

#[cfg(unix)]
struct RedirectFetch(std::sync::Arc<std::sync::Mutex<Vec<String>>>);
#[cfg(unix)]
struct RedirectHop(std::sync::Arc<std::sync::Mutex<Vec<String>>>);
#[cfg(unix)]
impl super::super::BrowserHopSession for RedirectHop {
    fn start<'a>(
        &'a mut self,
        url: &'a str,
        budget: &'a mut crate::transport::FetchBudget,
    ) -> Pin<
        Box<
            dyn Future<Output = Result<crate::transport::GuardedHop, crate::transport::FetchError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.lock().unwrap().push(url.to_owned());
            budget.requests_remaining -= 2;
            Ok(crate::transport::GuardedHop::Redirect {
                response: crate::transport::FetchResponse {
                    status: 302,
                    url: url.into(),
                    headers: hyper::HeaderMap::new(),
                    body: vec![],
                },
                continuation: crate::transport::HopContinuation::synthetic(
                    "https://example.test/final",
                ),
            })
        })
    }
    fn advance<'a>(
        &'a mut self,
        next: crate::transport::HopContinuation,
        budget: &'a mut crate::transport::FetchBudget,
    ) -> Pin<
        Box<
            dyn Future<Output = Result<crate::transport::GuardedHop, crate::transport::FetchError>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            self.0.lock().unwrap().push(next.url().to_string());
            budget.bytes_remaining -= 1;
            Ok(crate::transport::GuardedHop::Terminal(
                crate::transport::FetchResponse {
                    status: 200,
                    url: next.url().to_string(),
                    headers: hyper::HeaderMap::new(),
                    body: vec![1],
                },
            ))
        })
    }
}
#[cfg(unix)]
impl GuardedFetch for RedirectFetch {
    fn hop_session<'a>(
        &'a self,
        _: crate::transport::FetchOptions<'a>,
        _: &'a tokio_util::sync::CancellationToken,
    ) -> Result<Box<dyn super::super::BrowserHopSession + Send + 'a>, crate::transport::FetchError>
    {
        Ok(Box::new(RedirectHop(self.0.clone())))
    }
    fn fetch<'a>(
        &'a self,
        _: &'a str,
        _: &'a crate::transport::FetchOptions<'a>,
        _: &'a tokio_util::sync::CancellationToken,
        _: &'a mut crate::transport::FetchBudget,
    ) -> Pin<
        Box<
            dyn Future<
                    Output = Result<crate::transport::FetchResponse, crate::transport::FetchError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async { Err(crate::transport::FetchError::InvalidOptions) })
    }
}
#[cfg(unix)]
#[tokio::test]
async fn redirect_continuation_requires_exact_predecessor_and_spends_once() {
    use super::super::hops::HopRequest;
    let sends = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let fetch = RedirectFetch(sends.clone());
    let cancel = tokio_util::sync::CancellationToken::new();
    let mut mediator = Mediator::new(&fetch, &[], None, Duration::from_secs(5), &cancel);
    let request = |id, predecessor, url| HopRequest {
        route: RouteRequest {
            url,
            method: "GET",
            resource_type: "script",
        },
        target: "target",
        id,
        predecessor,
        frame: "frame",
    };
    assert_eq!(
        mediator
            .route_hop(request("a", None, "https://example.test/start"))
            .await
            .unwrap()
            .status,
        302
    );
    assert_eq!(sends.lock().unwrap().len(), 1);
    assert_eq!(
        mediator.budget.requests_remaining,
        super::super::MAX_REQUESTS - 2
    );
    assert_eq!(
        mediator
            .route_hop(request("b", Some("a"), "https://example.test/final"))
            .await
            .unwrap()
            .status,
        200
    );
    assert_eq!(sends.lock().unwrap().len(), 2);
    assert_eq!(
        mediator.budget.requests_remaining,
        super::super::MAX_REQUESTS - 2
    );
    assert_eq!(
        mediator.budget.bytes_remaining,
        super::super::MAX_TOTAL_BYTES - 1
    );
    assert!(
        mediator
            .route_hop(request("c", Some("a"), "https://example.test/final"))
            .await
            .is_err()
    );
    assert_eq!(sends.lock().unwrap().len(), 2);
}

#[cfg(unix)]
#[tokio::test]
async fn rich_projection_requires_the_admitted_main_frame_url() {
    for (reported, succeeds) in [
        ("https://example.test/", true),
        ("https://other.test/", false),
    ] {
        let script = if succeeds {
            "import json,sys\nc=json.loads(sys.stdin.readline())\nprint(json.dumps({'url':c['url'].split('#')[0],'method':'GET','resource_type':'document','main_navigation':True,'target_id':'root','request_id':'1','redirected_request_id':None,'frame_id':'root'}),flush=True)\nassert json.loads(sys.stdin.readline())['ok']\nprint(json.dumps({'page':{'url':'https://example.test/','title':'Title','text':'Body','links':['/story'],'published_at':'2025-01-01'}}),flush=True)\n"
        } else {
            "import json,sys\nc=json.loads(sys.stdin.readline())\nprint(json.dumps({'url':c['url'].split('#')[0],'method':'GET','resource_type':'document','main_navigation':True,'target_id':'root','request_id':'1','redirected_request_id':None,'frame_id':'root'}),flush=True)\nassert json.loads(sys.stdin.readline())['ok']\nprint(json.dumps({'page':{'url':'https://other.test/','title':'Title','text':'Body','links':[],'published_at':None}}),flush=True)\n"
        };
        let (bridge, root) = fixture_bridge(script);
        let fetcher = FakeFetch;
        let cancel = tokio_util::sync::CancellationToken::new();
        let mut mediator = Mediator::new(&fetcher, &[], None, Duration::from_secs(5), &cancel);
        let result = bridge
            .render_page("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await;
        if succeeds {
            assert_eq!(result.unwrap().url, reported);
        } else {
            assert!(result.is_err());
        }
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(unix)]
struct EchoFetch;
#[cfg(unix)]
impl GuardedFetch for EchoFetch {
    fn terminal_fixture_only(&self) -> bool {
        true
    }
    fn fetch<'a>(
        &'a self,
        url: &'a str,
        _: &'a crate::transport::FetchOptions<'a>,
        _: &'a tokio_util::sync::CancellationToken,
        _: &'a mut crate::transport::FetchBudget,
    ) -> Pin<
        Box<
            dyn Future<
                    Output = Result<crate::transport::FetchResponse, crate::transport::FetchError>,
                > + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            Ok(crate::transport::FetchResponse {
                status: 200,
                url: url.to_owned(),
                headers: Default::default(),
                body: vec![],
            })
        })
    }
}

#[cfg(unix)]
#[tokio::test]
async fn rich_projection_tracks_later_navigation_and_rejects_oversized_fields() {
    const SCRIPT: &str = "import json,sys\nc=json.loads(sys.stdin.readline())\ndef route(url,id):\n print(json.dumps({'url':url,'method':'GET','resource_type':'document','main_navigation':True,'target_id':'root','request_id':id,'redirected_request_id':None,'frame_id':'root'}),flush=True)\n assert json.loads(sys.stdin.readline())['ok']\nroute(c['url'],'1')\nroute('https://example.test/next','2')\nprint(json.dumps({'page':{'url':'https://example.test/next','title':'Title','text':'Body','links':[],'published_at':None}}),flush=True)\n";
    const OVERSIZED: &str = "import json,sys\nc=json.loads(sys.stdin.readline())\nprint(json.dumps({'url':c['url'],'method':'GET','resource_type':'document','main_navigation':True,'target_id':'root','request_id':'1','redirected_request_id':None,'frame_id':'root'}),flush=True)\nassert json.loads(sys.stdin.readline())['ok']\nprint(json.dumps({'page':{'url':c['url'],'title':'x'*501,'text':'Body','links':[],'published_at':None}}),flush=True)\n";
    for (script, succeeds) in [(SCRIPT, true), (OVERSIZED, false)] {
        let (bridge, root) = fixture_bridge(script);
        let cancel = tokio_util::sync::CancellationToken::new();
        let mut mediator = Mediator::new(&EchoFetch, &[], None, Duration::from_secs(5), &cancel);
        let result = bridge
            .render_page("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await;
        if succeeds {
            assert_eq!(result.unwrap().url, "https://example.test/next");
        } else {
            assert!(result.is_err());
        }
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[cfg(unix)]
#[tokio::test]
async fn rich_projection_rejects_aggregate_encoded_link_budget() {
    const SCRIPT: &str = "import json,sys\nc=json.loads(sys.stdin.readline())\nprint(json.dumps({'url':c['url'],'method':'GET','resource_type':'document','main_navigation':True,'target_id':'root','request_id':'1','redirected_request_id':None,'frame_id':'root'}),flush=True)\nassert json.loads(sys.stdin.readline())['ok']\nprint(json.dumps({'page':{'url':c['url'],'title':'','text':'','links':['a'*4000]*33,'published_at':None}}),flush=True)\n";
    let (bridge, root) = fixture_bridge(SCRIPT);
    let cancel = tokio_util::sync::CancellationToken::new();
    let mut mediator = Mediator::new(&EchoFetch, &[], None, Duration::from_secs(5), &cancel);
    assert!(
        bridge
            .render_page("https://example.test/", Duration::ZERO, 100, &mut mediator)
            .await
            .is_err()
    );
    std::fs::remove_dir_all(root).unwrap();
}
