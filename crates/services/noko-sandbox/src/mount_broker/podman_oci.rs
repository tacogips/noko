//! Qualified OCI policy for the pinned rootful Podman/VFS profile. This check
//! does not authorize start; durable init/start and a verified witness are required.
use super::custody::CreateSpec;
use super::podman_authority::PodmanEngineIdentity;
use serde_json::{Value, json};
use std::path::{Component, Path};

/// Store roots and image path obtained from trusted host configuration and the
/// authenticated engine authority, never from the OCI document itself.
#[allow(dead_code)]
pub(super) struct TrustedPodmanPaths<'a> {
    pub graph_root: &'a Path,
    pub run_root: &'a Path,
    pub rootfs: &'a Path,
    pub image_path: &'a str,
}

fn safe_path(path: &Path) -> bool {
    path.is_absolute()
        && path
            .components()
            .all(|c| matches!(c, Component::RootDir | Component::Normal(_)))
}
fn keys(value: &Value, names: &[&str]) -> bool {
    value
        .as_object()
        .is_some_and(|o| o.keys().all(|k| names.contains(&k.as_str())))
}
fn pinned_identity(i: &PodmanEngineIdentity) -> bool {
    i.version == "5.4.2"
        && i.api_version == "5.4.2"
        && i.runtime_name == "runc"
        && i.runtime_path == "/usr/bin/runc"
        && i.runtime_version == "1.1.15+ds1"
        && i.oci_spec_version == "1.2.0"
        && i.cgroup_manager == "cgroupfs"
}
fn exact_members(actual: &Value, expected: &[Value]) -> bool {
    actual.as_array().is_some_and(|a| {
        a.len() == expected.len()
            && expected
                .iter()
                .all(|e| a.iter().filter(|v| *v == e).count() == 1)
    })
}

/// Verify the complete initialized OCI policy for the pinned engine. `identity`
/// and `paths` must come from authenticated authority, not the observed spec.
#[allow(dead_code)]
pub(super) fn verify_constraints(
    spec: &CreateSpec,
    id: &str,
    paths: &TrustedPodmanPaths<'_>,
    identity: &PodmanEngineIdentity,
    oci: &Value,
) -> bool {
    let Some(workload) = &spec.workload else {
        return false;
    };
    let Some((uid, gid)) = spec.user.split_once(':') else {
        return false;
    };
    let (Ok(uid), Ok(gid)) = (uid.parse::<u32>(), gid.parse::<u32>()) else {
        return false;
    };
    if uid == 0
        || gid == 0
        || spec.user != format!("{uid}:{gid}")
        || id.len() != 64
        || !id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        || !pinned_identity(identity)
        || !safe_path(paths.graph_root)
        || !safe_path(paths.run_root)
        || !safe_path(paths.rootfs)
        || !paths.rootfs.starts_with(paths.graph_root.join("vfs/dir"))
    {
        return false;
    }
    let Some(rootfs) = paths.rootfs.to_str() else {
        return false;
    };
    if !keys(
        oci,
        &[
            "ociVersion",
            "process",
            "root",
            "hostname",
            "mounts",
            "annotations",
            "linux",
        ],
    ) || oci["ociVersion"] != "1.2.0"
        || oci["hostname"] != id[..12]
        || oci["root"] != json!({"path":rootfs,"readonly":true})
        || oci["annotations"]
            != json!({"io.container.manager":"libpod","org.opencontainers.image.stopSignal":"15","org.systemd.property.KillSignal":"15","org.systemd.property.TimeoutStopUSec":"uint64 10000000"})
    {
        return false;
    }
    let process = &oci["process"];
    if !keys(
        process,
        &[
            "terminal",
            "user",
            "args",
            "env",
            "cwd",
            "capabilities",
            "noNewPrivileges",
            "rlimits",
            "apparmorProfile",
            "oomScoreAdj",
        ],
    ) || !(process.get("terminal").is_none() || process["terminal"] == false)
        || process["noNewPrivileges"] != true
        || process["args"] != json!(workload.argv)
        || process["cwd"] != workload.working_dir
        || process["user"] != json!({"uid":uid,"gid":gid,"additionalGids":[gid]})
        || process["apparmorProfile"] != "containers-default-0.62.2"
        || process["oomScoreAdj"] != 0
        || !exact_members(
            &process["rlimits"],
            &[
                json!({"type":"RLIMIT_NOFILE","hard":1048576,"soft":1048576}),
                json!({"type":"RLIMIT_NPROC","hard":1048576,"soft":1048576}),
            ],
        )
    {
        return false;
    }
    let caps = &process["capabilities"];
    if !keys(
        caps,
        &[
            "bounding",
            "effective",
            "permitted",
            "inheritable",
            "ambient",
        ],
    ) || caps
        .as_object()
        .is_none_or(|o| o.values().any(|v| v != &json!([])))
    {
        return false;
    }
    let mut env = workload.env.clone();
    env.extend([
        format!("PATH={}", paths.image_path),
        "container=podman".into(),
        format!("HOSTNAME={}", &id[..12]),
    ]);
    env.sort();
    let Some(mut actual_env) = process["env"].as_array().and_then(|a| {
        a.iter()
            .map(|v| v.as_str().map(str::to_owned))
            .collect::<Option<Vec<_>>>()
    }) else {
        return false;
    };
    actual_env.sort();
    if env != actual_env {
        return false;
    }
    let linux = &oci["linux"];
    if !keys(
        linux,
        &[
            "namespaces",
            "resources",
            "sysctl",
            "cgroupsPath",
            "seccomp",
            "maskedPaths",
            "readonlyPaths",
        ],
    ) || linux["sysctl"] != json!({"net.ipv4.ping_group_range":"0 0"})
        || linux["cgroupsPath"] != format!("/libpod_parent/libpod-{id}")
        || linux["maskedPaths"]
            != json!([
                "/proc/acpi",
                "/proc/kcore",
                "/proc/keys",
                "/proc/latency_stats",
                "/proc/sched_debug",
                "/proc/scsi",
                "/proc/timer_list",
                "/proc/timer_stats",
                "/sys/devices/virtual/powercap",
                "/sys/firmware",
                "/sys/fs/selinux",
                "/sys/devices/virtual/powercap"
            ])
        || linux["readonlyPaths"]
            != json!([
                "/proc/asound",
                "/proc/bus",
                "/proc/fs",
                "/proc/irq",
                "/proc/sys",
                "/proc/sysrq-trigger"
            ])
        || serde_json::from_str::<Value>(PINNED_SECCOMP).ok().as_ref() != Some(&linux["seccomp"])
    {
        return false;
    }
    let namespaces: Vec<_> = ["pid", "network", "ipc", "uts", "mount", "cgroup"]
        .iter()
        .map(|kind| json!({"type":kind}))
        .collect();
    let memory = u64::from(workload.memory_mib) * 1024 * 1024;
    if !exact_members(&linux["namespaces"], &namespaces)
        || linux["resources"]
            != json!({"devices":[{"allow":false,"access":"rwm"}],"memory":{"limit":memory,"swap":memory},"cpu":{"quota":u64::from(workload.cpus)*100000,"period":100000},"pids":{"limit":workload.pids}})
    {
        return false;
    }
    let graph = paths
        .graph_root
        .join("vfs-containers")
        .join(id)
        .join("userdata");
    let run = paths
        .run_root
        .join("vfs-containers")
        .join(id)
        .join("userdata");
    let Some(graph) = graph.to_str() else {
        return false;
    };
    let Some(run) = run.to_str() else {
        return false;
    };
    let mut expected = vec![
        json!({"destination":"/sys","type":"sysfs","source":"sysfs","options":["nosuid","noexec","nodev","ro"]}),
        json!({"destination":"/dev","type":"tmpfs","source":"tmpfs","options":["nosuid","strictatime","mode=755","size=65536k"]}),
        json!({"destination":"/proc","type":"proc","source":"proc","options":["nosuid","noexec","nodev"]}),
        json!({"destination":"/dev/mqueue","type":"mqueue","source":"mqueue","options":["nosuid","noexec","nodev"]}),
        json!({"destination":"/dev/pts","type":"devpts","source":"devpts","options":["nosuid","noexec","newinstance","ptmxmode=0666","mode=0620","gid=5"]}),
        json!({"destination":"/sys/fs/cgroup","type":"cgroup","source":"cgroup","options":["rprivate","nosuid","noexec","nodev","relatime","ro"]}),
        json!({"destination":"/dev/shm","type":"bind","source":format!("{graph}/shm"),"options":["bind","rprivate","nosuid","noexec","nodev"]}),
    ];
    for dest in ["/tmp", "/run", "/var/tmp"] {
        expected.push(json!({"destination":dest,"type":"tmpfs","source":"tmpfs","options":["rw","rprivate","nosuid","nodev","tmpcopyup"]}));
    }
    for (dest, base, name) in [
        ("/etc/hosts", run, "hosts"),
        ("/etc/hostname", run, "hostname"),
        ("/run/.containerenv", run, ".containerenv"),
        ("/etc/passwd", graph, "passwd"),
        ("/etc/group", graph, "group"),
    ] {
        expected.push(json!({"destination":dest,"type":"bind","source":format!("{base}/{name}"),"options":["bind","rprivate","ro","nosuid","noexec","nodev"]}));
    }
    for mount in &spec.mounts {
        let mode = if mount.read_only { "ro" } else { "rw" };
        expected.push(json!({"destination":mount.target,"type":"bind","source":mount.source,"options":[mode,"rprivate","noexec","nosuid","nodev","rbind"]}));
    }
    exact_members(&oci["mounts"], &expected)
}

// Exact default generated by Podman 5.4.2, runc 1.1.15 and libseccomp 2.6.0
// on arm64; equality rejects any altered syscall rule or unknown field.
const PINNED_SECCOMP: &str = r#"{"architectures":["SCMP_ARCH_AARCH64","SCMP_ARCH_ARM"],"defaultAction":"SCMP_ACT_ERRNO","defaultErrnoRet":38,"syscalls":[{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["bdflush","cachestat","futex_requeue","futex_wait","futex_waitv","futex_wake","io_pgetevents","io_pgetevents_time64","kexec_file_load","kexec_load","map_shadow_stack","migrate_pages","move_pages","nfsservctl","nice","oldfstat","oldlstat","oldolduname","oldstat","olduname","pciconfig_iobase","pciconfig_read","pciconfig_write","sgetmask","ssetmask","swapoff","swapon","syscall","sysfs","uselib","userfaultfd","ustat","vm86","vm86old","vmsplice"]},{"action":"SCMP_ACT_ALLOW","names":["_llseek","_newselect","accept","accept4","access","adjtimex","alarm","bind","brk","capget","capset","chdir","chmod","chown","chown32","clock_adjtime","clock_adjtime64","clock_getres","clock_getres_time64","clock_gettime","clock_gettime64","clock_nanosleep","clock_nanosleep_time64","clone","clone3","close","close_range","connect","copy_file_range","creat","dup","dup2","dup3","epoll_create","epoll_create1","epoll_ctl","epoll_ctl_old","epoll_pwait","epoll_pwait2","epoll_wait","epoll_wait_old","eventfd","eventfd2","execve","execveat","exit","exit_group","faccessat","faccessat2","fadvise64","fadvise64_64","fallocate","fanotify_mark","fchdir","fchmod","fchmodat","fchmodat2","fchown","fchown32","fchownat","fcntl","fcntl64","fdatasync","fgetxattr","flistxattr","flock","fork","fremovexattr","fsconfig","fsetxattr","fsmount","fsopen","fspick","fstat","fstat64","fstatat64","fstatfs","fstatfs64","fsync","ftruncate","ftruncate64","futex","futex_time64","futimesat","get_mempolicy","get_robust_list","get_thread_area","getcpu","getcwd","getdents","getdents64","getegid","getegid32","geteuid","geteuid32","getgid","getgid32","getgroups","getgroups32","getitimer","getpeername","getpgid","getpgrp","getpid","getppid","getpriority","getrandom","getresgid","getresgid32","getresuid","getresuid32","getrlimit","getrusage","getsid","getsockname","getsockopt","gettid","gettimeofday","getuid","getuid32","getxattr","inotify_add_watch","inotify_init","inotify_init1","inotify_rm_watch","io_cancel","io_destroy","io_getevents","io_setup","io_submit","ioctl","ioprio_get","ioprio_set","ipc","keyctl","kill","landlock_add_rule","landlock_create_ruleset","landlock_restrict_self","lchown","lchown32","lgetxattr","link","linkat","listen","listxattr","llistxattr","lremovexattr","lseek","lsetxattr","lstat","lstat64","madvise","mbind","membarrier","memfd_create","memfd_secret","mincore","mkdir","mkdirat","mknod","mknodat","mlock","mlock2","mlockall","mmap","mmap2","mount","mount_setattr","move_mount","mprotect","mq_getsetattr","mq_notify","mq_open","mq_timedreceive","mq_timedreceive_time64","mq_timedsend","mq_timedsend_time64","mq_unlink","mremap","msgctl","msgget","msgrcv","msgsnd","msync","munlock","munlockall","munmap","name_to_handle_at","nanosleep","newfstatat","open","open_tree","openat","openat2","pause","pidfd_getfd","pidfd_open","pidfd_send_signal","pipe","pipe2","pivot_root","pkey_alloc","pkey_free","pkey_mprotect","poll","ppoll","ppoll_time64","prctl","pread64","preadv","preadv2","prlimit64","process_mrelease","process_vm_readv","process_vm_writev","pselect6","pselect6_time64","ptrace","pwrite64","pwritev","pwritev2","read","readahead","readlink","readlinkat","readv","reboot","recv","recvfrom","recvmmsg","recvmmsg_time64","recvmsg","remap_file_pages","removexattr","rename","renameat","renameat2","restart_syscall","rmdir","rseq","rt_sigaction","rt_sigpending","rt_sigprocmask","rt_sigqueueinfo","rt_sigreturn","rt_sigsuspend","rt_sigtimedwait","rt_sigtimedwait_time64","rt_tgsigqueueinfo","sched_get_priority_max","sched_get_priority_min","sched_getaffinity","sched_getattr","sched_getparam","sched_getscheduler","sched_rr_get_interval","sched_rr_get_interval_time64","sched_setaffinity","sched_setattr","sched_setparam","sched_setscheduler","sched_yield","seccomp","select","semctl","semget","semop","semtimedop","semtimedop_time64","send","sendfile","sendfile64","sendmmsg","sendmsg","sendto","set_mempolicy","set_robust_list","set_thread_area","set_tid_address","setfsgid","setfsgid32","setfsuid","setfsuid32","setgid","setgid32","setgroups","setgroups32","setitimer","setns","setpgid","setpriority","setregid","setregid32","setresgid","setresgid32","setresuid","setresuid32","setreuid","setreuid32","setrlimit","setsid","setsockopt","setuid","setuid32","setxattr","shmat","shmctl","shmdt","shmget","shutdown","sigaltstack","signal","signalfd","signalfd4","sigprocmask","sigreturn","socketcall","socketpair","splice","stat","stat64","statfs","statfs64","statx","symlink","symlinkat","sync","sync_file_range","syncfs","sysinfo","syslog","tee","tgkill","time","timer_create","timer_delete","timer_getoverrun","timer_gettime","timer_gettime64","timer_settime","timer_settime64","timerfd_create","timerfd_gettime","timerfd_gettime64","timerfd_settime","timerfd_settime64","times","tkill","truncate","truncate64","ugetrlimit","umask","umount","umount2","uname","unlink","unlinkat","unshare","utime","utimensat","utimensat_time64","utimes","vfork","wait4","waitid","waitpid","write","writev"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":0,"op":"SCMP_CMP_EQ","value":0}],"names":["personality"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":0,"op":"SCMP_CMP_EQ","value":8}],"names":["personality"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":0,"op":"SCMP_CMP_EQ","value":131072}],"names":["personality"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":0,"op":"SCMP_CMP_EQ","value":131080}],"names":["personality"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":0,"op":"SCMP_CMP_EQ","value":4294967295}],"names":["personality"]},{"action":"SCMP_ACT_ALLOW","names":["arm_fadvise64_64","arm_sync_file_range","breakpoint","cacheflush","set_tls","sync_file_range2"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["open_by_handle_at"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["fanotify_init","lookup_dcookie","perf_event_open","quotactl","quotactl_fd","setdomainname","sethostname","setns"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["chroot"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["delete_module","finit_module","init_module","query_module"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["acct"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["kcmp","process_madvise"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["ioperm","iopl"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["clock_settime","clock_settime64","settimeofday","stime"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["vhangup"]},{"action":"SCMP_ACT_ERRNO","args":[{"index":0,"op":"SCMP_CMP_EQ","value":16},{"index":2,"op":"SCMP_CMP_EQ","value":9}],"errnoRet":22,"names":["socket"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":2,"op":"SCMP_CMP_NE","value":9}],"names":["socket"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":0,"op":"SCMP_CMP_NE","value":16}],"names":["socket"]},{"action":"SCMP_ACT_ALLOW","args":[{"index":2,"op":"SCMP_CMP_NE","value":9}],"names":["socket"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["bpf"]},{"action":"SCMP_ACT_ERRNO","errnoRet":1,"names":["perf_event_open"]}]}"#;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mount_broker::custody::{CreateMount, Workload};

    fn fixture() -> (CreateSpec, Value) {
        let spec = CreateSpec {
            image: "sha256:test".into(),
            user: "65534:65534".into(),
            mounts: vec![CreateMount {
                source: "/fixture/stage".into(),
                target: "/fixture/source".into(),
                read_only: false,
            }],
            workload: Some(Workload {
                argv: vec!["/fixture".into(), "/fixture/synthetic-sentinel".into()],
                env: vec![
                    "HOME=/fixture/source/home".into(),
                    "TEMP=/fixture/source/tmp".into(),
                    "TMP=/fixture/source/tmp".into(),
                    "TMPDIR=/fixture/source/tmp".into(),
                ],
                working_dir: "/fixture/source".into(),
                memory_mib: 512,
                cpus: 1,
                pids: 128,
                stdin_len: None,
                stdin: None,
            }),
        };
        let mut oci: Value = serde_json::from_str(FIXTURE).unwrap();
        oci["linux"]["seccomp"] = serde_json::from_str(PINNED_SECCOMP).unwrap();
        (spec, oci)
    }
    fn identity() -> PodmanEngineIdentity {
        PodmanEngineIdentity {
            version: "5.4.2".into(),
            api_version: "5.4.2".into(),
            runtime_name: "runc".into(),
            runtime_path: "/usr/bin/runc".into(),
            runtime_version: "1.1.15+ds1".into(),
            oci_spec_version: "1.2.0".into(),
            cgroup_manager: "cgroupfs".into(),
        }
    }
    #[test]
    fn accepts_qualified_profile_and_rejects_widening() {
        let (spec, oci) = fixture();
        let id = "a".repeat(64);
        let paths = TrustedPodmanPaths {
            graph_root: Path::new("/fixture/podman-root"),
            run_root: Path::new("/fixture/podman-run"),
            rootfs: Path::new(
                "/fixture/podman-root/vfs/dir/a59c10022d85724dd4e2964d53f01a02b512fde0fe0324564ef366638514c120",
            ),
            image_path: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        };
        assert!(verify_constraints(&spec, &id, &paths, &identity(), &oci));
        for (pointer, value) in [
            ("/process/args/0", json!("/other")),
            ("/process/env/0", json!("PATH=/other")),
            ("/process/user/uid", json!(0)),
            ("/process/user/additionalGids", json!([65534, 0])),
            ("/process/cwd", json!("/")),
            ("/process/noNewPrivileges", json!(false)),
            ("/process/capabilities/effective", json!(["CAP_SYS_ADMIN"])),
            ("/root/readonly", json!(false)),
            ("/linux/resources/pids/limit", json!(129)),
            ("/linux/namespaces/0/path", json!("/proc/1/ns/pid")),
            ("/linux/seccomp/defaultAction", json!("SCMP_ACT_ALLOW")),
            ("/linux/cgroupsPath", json!("/other")),
            ("/mounts/5/source", json!("/etc/hosts")),
            ("/mounts/5/options/2", json!("rw")),
            ("/process/rlimits/0/hard", json!(1048577)),
            ("/linux/sysctl/net.ipv4.ping_group_range", json!("0 65535")),
        ] {
            let mut changed = oci.clone();
            if pointer == "/process/capabilities/effective" {
                changed["process"]["capabilities"]["effective"] = value;
            } else if pointer == "/linux/namespaces/0/path" {
                changed["linux"]["namespaces"][0]["path"] = value;
            } else {
                *changed.pointer_mut(pointer).unwrap() = value;
            }
            assert!(
                !verify_constraints(&spec, &id, &paths, &identity(), &changed),
                "{pointer}"
            );
        }
        let mut changed = oci.clone();
        changed["mounts"].as_array_mut().unwrap().push(json!({}));
        assert!(!verify_constraints(
            &spec,
            &id,
            &paths,
            &identity(),
            &changed
        ));
        let mut changed_identity = identity();
        changed_identity.runtime_version = "other".into();
        assert!(!verify_constraints(
            &spec,
            &id,
            &paths,
            &changed_identity,
            &oci
        ));
    }
    const FIXTURE: &str = r#"{"ociVersion":"1.2.0","process":{"user":{"uid":65534,"gid":65534,"additionalGids":[65534]},"args":["/fixture","/fixture/synthetic-sentinel"],"env":["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin","container=podman","HOME=/fixture/source/home","TEMP=/fixture/source/tmp","TMP=/fixture/source/tmp","TMPDIR=/fixture/source/tmp","HOSTNAME=aaaaaaaaaaaa"],"cwd":"/fixture/source","capabilities":{},"rlimits":[{"type":"RLIMIT_NOFILE","hard":1048576,"soft":1048576},{"type":"RLIMIT_NPROC","hard":1048576,"soft":1048576}],"noNewPrivileges":true,"apparmorProfile":"containers-default-0.62.2","oomScoreAdj":0},"root":{"path":"/fixture/podman-root/vfs/dir/a59c10022d85724dd4e2964d53f01a02b512fde0fe0324564ef366638514c120","readonly":true},"hostname":"aaaaaaaaaaaa","mounts":[{"destination":"/sys","type":"sysfs","source":"sysfs","options":["nosuid","noexec","nodev","ro"]},{"destination":"/dev","type":"tmpfs","source":"tmpfs","options":["nosuid","strictatime","mode=755","size=65536k"]},{"destination":"/tmp","type":"tmpfs","source":"tmpfs","options":["rw","rprivate","nosuid","nodev","tmpcopyup"]},{"destination":"/run","type":"tmpfs","source":"tmpfs","options":["rw","rprivate","nosuid","nodev","tmpcopyup"]},{"destination":"/proc","type":"proc","source":"proc","options":["nosuid","noexec","nodev"]},{"destination":"/etc/hosts","type":"bind","source":"/fixture/podman-run/vfs-containers/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/userdata/hosts","options":["bind","rprivate","ro","nosuid","noexec","nodev"]},{"destination":"/var/tmp","type":"tmpfs","source":"tmpfs","options":["rw","rprivate","nosuid","nodev","tmpcopyup"]},{"destination":"/dev/mqueue","type":"mqueue","source":"mqueue","options":["nosuid","noexec","nodev"]},{"destination":"/dev/pts","type":"devpts","source":"devpts","options":["nosuid","noexec","newinstance","ptmxmode=0666","mode=0620","gid=5"]},{"destination":"/dev/shm","type":"bind","source":"/fixture/podman-root/vfs-containers/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/userdata/shm","options":["bind","rprivate","nosuid","noexec","nodev"]},{"destination":"/etc/passwd","type":"bind","source":"/fixture/podman-root/vfs-containers/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/userdata/passwd","options":["bind","rprivate","ro","nosuid","noexec","nodev"]},{"destination":"/etc/group","type":"bind","source":"/fixture/podman-root/vfs-containers/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/userdata/group","options":["bind","rprivate","ro","nosuid","noexec","nodev"]},{"destination":"/run/.containerenv","type":"bind","source":"/fixture/podman-run/vfs-containers/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/userdata/.containerenv","options":["bind","rprivate","ro","nosuid","noexec","nodev"]},{"destination":"/etc/hostname","type":"bind","source":"/fixture/podman-run/vfs-containers/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/userdata/hostname","options":["bind","rprivate","ro","nosuid","noexec","nodev"]},{"destination":"/sys/fs/cgroup","type":"cgroup","source":"cgroup","options":["rprivate","nosuid","noexec","nodev","relatime","ro"]},{"destination":"/fixture/source","type":"bind","source":"/fixture/stage","options":["rw","rprivate","noexec","nosuid","nodev","rbind"]}],"annotations":{"io.container.manager":"libpod","org.opencontainers.image.stopSignal":"15","org.systemd.property.KillSignal":"15","org.systemd.property.TimeoutStopUSec":"uint64 10000000"},"linux":{"sysctl":{"net.ipv4.ping_group_range":"0 0"},"resources":{"devices":[{"allow":false,"access":"rwm"}],"memory":{"limit":536870912,"swap":536870912},"cpu":{"quota":100000,"period":100000},"pids":{"limit":128}},"cgroupsPath":"/libpod_parent/libpod-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","namespaces":[{"type":"pid"},{"type":"network"},{"type":"ipc"},{"type":"uts"},{"type":"mount"},{"type":"cgroup"}],"seccomp":null,"maskedPaths":["/proc/acpi","/proc/kcore","/proc/keys","/proc/latency_stats","/proc/sched_debug","/proc/scsi","/proc/timer_list","/proc/timer_stats","/sys/devices/virtual/powercap","/sys/firmware","/sys/fs/selinux","/sys/devices/virtual/powercap"],"readonlyPaths":["/proc/asound","/proc/bus","/proc/fs","/proc/irq","/proc/sys","/proc/sysrq-trigger"]}}"#;
}

#[cfg(test)]
#[path = "../../tests/fixtures/podman_oci_native.rs"]
mod native_fixture;
