use super::*;
use crate::{
    package_store::{PackageStore, StoreConfig},
    skills::SkillScope,
};
use std::{fs, os::unix::fs::MetadataExt, process::Command};

#[test]
fn child_exits_during_checkpoint_build() {
    let base = std::env::current_dir().unwrap();
    let marker = base.join("checkpoint-build-test-marker");
    let Ok(bytes) = fs::read(marker) else {
        return;
    };
    let packages = base.join("packages");
    let guard = StoreGuard::exclusive_existing(Root::open(&packages, true, None).unwrap()).unwrap();
    let id = Uuid::new_v4();
    let build = Container::create(
        &guard.root().stable_path().unwrap(),
        &format!(".noko-flat-checkpoint-build-{id}-"),
    )
    .unwrap();
    create(&guard, id, &build).unwrap();
    build.root().write_atomic(FILE, &bytes, 0o600).unwrap();
    build.root().sync_dir(SyncMode::FullBarrier).unwrap();
    std::process::exit(73);
}

#[test]
fn interrupted_checkpoint_build_reclaimed_without_touching_views_or_neighbor() {
    for length in [31, 1024 * 1024] {
        let temp = tempfile::tempdir().unwrap();
        let canonical = temp.path().canonicalize().unwrap();
        let base = canonical.as_path();
        let packages = base.join("packages");
        fs::create_dir(&packages).unwrap();
        let root = Root::open(&packages, true, None).unwrap();
        drop(StoreGuard::exclusive(root).unwrap());
        let live = packages.join("live");
        let foreign = packages.join(".noko-flat-checkpoint-build-foreign");
        fs::write(&live, b"old live bytes").unwrap();
        fs::write(&foreign, b"foreign bytes").unwrap();
        let live_ino = fs::metadata(&live).unwrap().ino();
        let foreign_ino = fs::metadata(&foreign).unwrap().ino();
        fs::write(
            base.join("noko-lock.json"),
            b"{\"lockfileVersion\":1,\"generatedBy\":\"noko\",\"packages\":{}}",
        )
        .unwrap();
        fs::write(
            base.join("checkpoint-build-test-marker"),
            vec![b'x'; length],
        )
        .unwrap();
        let module = module_path!().split_once("::").unwrap().1;
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                &format!("{module}::child_exits_during_checkpoint_build"),
            ])
            .current_dir(base)
            .output()
            .unwrap();
        assert_eq!(
            output.status.code(),
            Some(73),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let build = fs::read_dir(&packages)
            .unwrap()
            .map(|e| e.unwrap().path())
            .find(|p| {
                p.file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with(".noko-flat-checkpoint-build-")
                    && p.is_dir()
            })
            .unwrap();
        assert_eq!(fs::metadata(build.join(FILE)).unwrap().len(), length as u64);
        assert!(!packages.join(".pkg-txn.json").exists());
        let store = PackageStore::new(
            StoreConfig::new(base.to_path_buf()),
            SkillScope::Project {
                working_directory: base,
            },
        );
        for writable in [false, true] {
            let view = store
                .read(writable, |_, _, _, snapshot| {
                    Ok(snapshot.selected_bytes.clone())
                })
                .unwrap();
            assert_eq!(
                view.unwrap(),
                fs::read(base.join("noko-lock.json")).unwrap()
            );
            assert!(build.exists());
        }
        for _ in 0..2 {
            assert!(matches!(
                store.remove("absent"),
                Err(crate::package_store::StoreError::Plan(crate::install_plan::PlanError::Invalid(name))) if name == "absent"
            ));
            assert!(!build.exists());
            assert_eq!(fs::metadata(&live).unwrap().ino(), live_ino);
            assert_eq!(fs::read(&live).unwrap(), b"old live bytes");
            assert_eq!(fs::metadata(&foreign).unwrap().ino(), foreign_ino);
            assert_eq!(fs::read(&foreign).unwrap(), b"foreign bytes");
        }
    }
}

#[test]
fn child_real_operation_stops_before_checkpoint_rename() {
    use crate::{
        integrity::inspect_package,
        manifest::INTEGRITY_FORMAT,
        materialize,
        package_store::{InstallSource, OperationOptions},
    };
    let base = std::env::current_dir().unwrap();
    let Ok(mode) = fs::read(base.join("real-operation-marker")) else {
        return;
    };
    let packages = base.join("packages");
    let store = PackageStore::new(
        StoreConfig::new(base.clone()),
        SkillScope::Project {
            working_directory: &base,
        },
    );
    fs::write(packages.join(".noko-test-checkpoint-build-stop"), b"stop").unwrap();
    if mode == b"remove" {
        let result = store.remove("fixture");
        panic!("remove did not reach checkpoint: {result:?}");
    }
    let source = base.join("source");
    fs::create_dir_all(source.join("recipe")).unwrap();
    fs::write(source.join("recipe/AGENTS.md"), b"# Package recipe").unwrap();
    fs::write(
        source.join("workflow.json"),
        br#"{"id":"fixture","nodes":[]}"#,
    )
    .unwrap();
    let manifest = source.join("noko-package.json");
    let mut metadata = serde_json::json!({"name":"fixture","version":"1.0.0","workflow":"workflow.json", "skills":[{"vendor":"agents","name":"rules","sourcePath":"recipe/AGENTS.md"}], "integrity":{"algorithm":"sha256","format":INTEGRITY_FORMAT,"digest":format!("sha256:{}", "0".repeat(64))}});
    fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
    metadata["integrity"]["digest"] = inspect_package(&source).unwrap().digest().into();
    fs::write(&manifest, serde_json::to_vec(&metadata).unwrap()).unwrap();
    let materialized = materialize::source(&source, &base, None).unwrap();
    let result = store.install(
        &[InstallSource {
            materialized: &materialized,
            expected_digest: materialized.inspection().digest(),
            branch: None,
        }],
        OperationOptions {
            overwrite: true,
            ..Default::default()
        },
        |_| false,
    );
    panic!("install did not reach checkpoint: {result:?}");
}

#[test]
fn child_reopens_for_witness_retirement() {
    let base = std::env::current_dir().unwrap();
    if !base.join("retire-witness-marker").exists() {
        return;
    }
    let store = PackageStore::new(
        StoreConfig::new(base.clone()),
        SkillScope::Project {
            working_directory: &base,
        },
    );
    panic!(
        "writer did not reach witness retirement: {:?}",
        store.remove("absent")
    );
}

#[test]
fn real_remove_and_mixed_install_reclaim_checkpoint_build() {
    for (mode, published, after, legacy) in [b"remove".as_slice(), b"install".as_slice()]
        .into_iter()
        .flat_map(|mode| {
            [false, true].into_iter().flat_map(move |published| {
                [false, true].into_iter().flat_map(move |after| {
                    [false, true]
                        .into_iter()
                        .map(move |legacy| (mode, published, after, legacy))
                })
            })
        })
    {
        let temp = tempfile::tempdir().unwrap();
        let canonical = temp.path().canonicalize().unwrap();
        let base = canonical.as_path();
        let packages = base.join("packages");
        fs::create_dir(&packages).unwrap();
        drop(StoreGuard::exclusive(Root::open(&packages, true, None).unwrap()).unwrap());
        fs::create_dir(packages.join("fixture")).unwrap();
        let live = packages.join("fixture/data");
        fs::write(&live, b"old live bytes").unwrap();
        let foreign = packages.join(format!(
            ".noko-flat-checkpoint-build-{}-{}",
            Uuid::new_v4(),
            Uuid::new_v4().simple()
        ));
        fs::create_dir(&foreign).unwrap();
        fs::write(foreign.join("checkpoint.json"), b"foreign bytes").unwrap();
        let live_ino = fs::metadata(&live).unwrap().ino();
        let foreign_ino = fs::metadata(&foreign).unwrap().ino();
        let foreign_file_ino = fs::metadata(foreign.join("checkpoint.json")).unwrap().ino();
        let lock = serde_json::json!({"lockfileVersion":1,"generatedBy":"noko","packages":{
            "fixture":{"name":"fixture","kind":"workflow","source":{"kind":"Source"},
                "integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1",
                    "digest":format!("sha256:{}", "0".repeat(64))}},
            "ballast":{"name":"ballast","kind":"workflow","source":{"kind":"Source","reference":"x".repeat(1024*1024)}}
        }});
        let lock_bytes = serde_json::to_vec(&lock).unwrap();
        fs::write(base.join("noko-lock.json"), &lock_bytes).unwrap();
        let lock_ino = fs::metadata(base.join("noko-lock.json")).unwrap().ino();
        eprintln!(
            "before mode={:?} live={} inode={} foreign={} inode={} lock={} inode={}",
            mode,
            hash(b"old live bytes"),
            live_ino,
            hash(b"foreign bytes"),
            foreign_ino,
            hash(&lock_bytes),
            lock_ino
        );
        fs::write(base.join("real-operation-marker"), mode).unwrap();
        let module = module_path!().split_once("::").unwrap().1;
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                &format!("{module}::child_real_operation_stops_before_checkpoint_rename"),
            ])
            .current_dir(base)
            .output()
            .unwrap();
        assert_eq!(
            output.status.code(),
            Some(74),
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        fs::remove_file(packages.join(".noko-test-checkpoint-build-stop")).unwrap();
        let build = fs::read_dir(&packages)
            .unwrap()
            .map(|e| e.unwrap().path())
            .find(|p| {
                p != &foreign
                    && p.file_name()
                        .unwrap()
                        .to_string_lossy()
                        .starts_with(".noko-flat-checkpoint-build-")
                    && p.is_dir()
            })
            .unwrap();
        assert!(fs::metadata(build.join(FILE)).unwrap().len() >= 1024 * 1024);
        assert!(!packages.join(".pkg-txn.json").exists());
        let witness = fs::read_dir(&packages)
            .unwrap()
            .map(|e| e.unwrap().path())
            .find(|p| {
                p.file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with(WITNESS_PREFIX)
            })
            .unwrap();
        let record: serde_json::Value =
            serde_json::from_slice(&fs::read(&witness).unwrap()).unwrap();
        let id = Uuid::parse_str(record["transaction"].as_str().unwrap()).unwrap();
        let checkpoint = packages.join(name_for(id));
        if published {
            fs::rename(&build, &checkpoint).unwrap();
        }
        if legacy {
            let bytes = fs::read(&witness).unwrap();
            fs::remove_file(&witness).unwrap();
            fs::create_dir(&witness).unwrap();
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&witness, fs::Permissions::from_mode(0o700)).unwrap();
            fs::write(witness.join(WITNESS_FILE), bytes).unwrap();
            fs::set_permissions(
                witness.join(WITNESS_FILE),
                fs::Permissions::from_mode(0o600),
            )
            .unwrap();
        }
        let store = PackageStore::new(
            StoreConfig::new(base.to_path_buf()),
            SkillScope::Project {
                working_directory: base,
            },
        );
        for writable in [false, true] {
            assert_eq!(
                store
                    .read(writable, |_, _, _, snapshot| Ok(snapshot
                        .selected_bytes
                        .clone()))
                    .unwrap()
                    .unwrap(),
                lock_bytes
            );
            assert!(if published {
                checkpoint.exists()
            } else {
                build.exists()
            });
        }
        fs::write(base.join("retire-witness-marker"), b"stop").unwrap();
        let hook = if after {
            ".noko-test-witness-after-unlink"
        } else {
            ".noko-test-witness-before-unlink"
        };
        fs::write(packages.join(hook), b"stop").unwrap();
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                &format!("{module}::child_reopens_for_witness_retirement"),
            ])
            .current_dir(base)
            .output()
            .unwrap();
        assert_eq!(
            output.status.code(),
            Some(if after { 76 } else { 75 }),
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        fs::remove_file(packages.join(hook)).unwrap();
        for _ in 0..2 {
            assert!(matches!(
                store.remove("absent"),
                Err(crate::package_store::StoreError::Plan(crate::install_plan::PlanError::Invalid(name))) if name == "absent"
            ));
            assert!(!build.exists());
            assert!(!checkpoint.join(FILE).exists());
            if legacy {
                assert!(witness.is_dir());
            } else {
                assert!(!witness.exists());
            }
            assert_eq!(
                fs::metadata(foreign.join("checkpoint.json")).unwrap().ino(),
                foreign_file_ino
            );
            assert_eq!(fs::read(&live).unwrap(), b"old live bytes");
            assert_eq!(fs::metadata(&live).unwrap().ino(), live_ino);
            assert_eq!(
                fs::read(foreign.join("checkpoint.json")).unwrap(),
                b"foreign bytes"
            );
            assert_eq!(fs::metadata(&foreign).unwrap().ino(), foreign_ino);
            assert_eq!(fs::read(base.join("noko-lock.json")).unwrap(), lock_bytes);
            assert_eq!(
                fs::metadata(base.join("noko-lock.json")).unwrap().ino(),
                lock_ino
            );
            eprintln!(
                "after mode={:?} live={} inode={} foreign={} inode={} lock={} inode={}",
                mode,
                hash(&fs::read(&live).unwrap()),
                fs::metadata(&live).unwrap().ino(),
                hash(&fs::read(foreign.join("checkpoint.json")).unwrap()),
                fs::metadata(&foreign).unwrap().ino(),
                hash(&fs::read(base.join("noko-lock.json")).unwrap()),
                fs::metadata(base.join("noko-lock.json")).unwrap().ino()
            );
        }
    }
}
