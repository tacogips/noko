#![cfg(unix)]

use miniz_oxide::deflate::compress_to_vec;
use noko_pkg::archive::{
    ArchiveError, ArchiveMethod, extract_archive, pack_archive, pack_archive_with_method,
};
use std::{
    collections::BTreeSet,
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::Path,
};

const PAYLOAD: &[u8] = b"{\"id\":\"archive-fixture\",\"nodes\":[]}\n";

#[derive(Clone, Copy)]
enum Method {
    Store,
    Deflate,
}

#[derive(Clone, Copy)]
enum Descriptor {
    Classic { signed: bool },
    Wide { signed: bool },
}

struct Member<'a> {
    name: String,
    bytes: &'a [u8],
    method: Method,
    descriptor: Option<Descriptor>,
    declared: Option<u32>,
    unix_mode: Option<u32>,
}

impl<'a> Member<'a> {
    fn new(name: impl Into<String>, bytes: &'a [u8]) -> Self {
        Self {
            name: name.into(),
            bytes,
            method: Method::Store,
            descriptor: None,
            declared: None,
            unix_mode: None,
        }
    }
}

struct Record {
    local: usize,
    descriptor: usize,
    central: usize,
    packed: u32,
}

struct Fixture {
    bytes: Vec<u8>,
    records: Vec<Record>,
    zip64_end: Option<usize>,
    end: usize,
}

fn put16(bytes: &mut Vec<u8>, value: u16) {
    bytes.extend(value.to_le_bytes());
}

fn put32(bytes: &mut Vec<u8>, value: u32) {
    bytes.extend(value.to_le_bytes());
}

fn put64(bytes: &mut Vec<u8>, value: u64) {
    bytes.extend(value.to_le_bytes());
}

fn replace32(bytes: &mut [u8], index: usize, value: u32) {
    bytes[index..index + 4].copy_from_slice(&value.to_le_bytes());
}

fn crc32(bytes: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &byte in bytes {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ if crc & 1 == 0 { 0 } else { 0xedb8_8320 };
        }
    }
    !crc
}

fn archive(items: &[Member<'_>]) -> Fixture {
    archive_with_end(items, false)
}

fn archive_with_end(items: &[Member<'_>], force_zip64: bool) -> Fixture {
    let mut bytes = Vec::new();
    let mut central = Vec::new();
    let mut records = Vec::with_capacity(items.len());
    for item in items {
        let offset = bytes.len();
        let name = item.name.as_bytes();
        let crc = crc32(item.bytes);
        let packed = match item.method {
            Method::Store => std::borrow::Cow::Borrowed(item.bytes),
            Method::Deflate => std::borrow::Cow::Owned(compress_to_vec(item.bytes, 6)),
        };
        let method = if matches!(item.method, Method::Store) {
            0
        } else {
            8
        };
        let size = item.declared.unwrap_or(item.bytes.len() as u32);
        let flags = 0x0800 | if item.descriptor.is_some() { 8 } else { 0 };
        let wide = matches!(item.descriptor, Some(Descriptor::Wide { .. }));
        let version = if wide { 45 } else { 20 };
        bytes.extend(b"PK\x03\x04");
        for field in [version, flags, method, 0, 33] {
            put16(&mut bytes, field);
        }
        put32(&mut bytes, if item.descriptor.is_some() { 0 } else { crc });
        for field in [packed.len() as u32, size] {
            let local = match item.descriptor {
                None => field,
                Some(Descriptor::Classic { .. }) => 0,
                Some(Descriptor::Wide { .. }) => u32::MAX,
            };
            put32(&mut bytes, local);
        }
        put16(&mut bytes, name.len() as u16);
        put16(&mut bytes, if wide { 20 } else { 0 });
        bytes.extend(name);
        if wide {
            put16(&mut bytes, 1);
            put16(&mut bytes, 16);
            put64(&mut bytes, 0);
            put64(&mut bytes, 0);
        }
        bytes.extend(packed.as_ref());
        let descriptor = bytes.len();
        if let Some(layout) = item.descriptor {
            let (wide, signed) = match layout {
                Descriptor::Classic { signed } => (false, signed),
                Descriptor::Wide { signed } => (true, signed),
            };
            if signed {
                bytes.extend(b"PK\x07\x08");
            }
            put32(&mut bytes, crc);
            for field in [packed.len() as u32, size] {
                if wide {
                    put64(&mut bytes, u64::from(field));
                } else {
                    put32(&mut bytes, field);
                }
            }
        }

        let central_offset = central.len();
        central.extend(b"PK\x01\x02");
        let origin = if item.unix_mode.is_some() { 0x0300 } else { 0 };
        for field in [origin | version, version, flags, method, 0, 33] {
            put16(&mut central, field);
        }
        for field in [crc, packed.len() as u32, size] {
            put32(&mut central, field);
        }
        for field in [name.len() as u16, 0, 0, 0, 0] {
            put16(&mut central, field);
        }
        put32(&mut central, item.unix_mode.unwrap_or(0) << 16);
        put32(&mut central, offset as u32);
        central.extend(name);
        records.push(Record {
            local: offset,
            descriptor,
            central: central_offset,
            packed: packed.len() as u32,
        });
    }
    let central_start = bytes.len();
    let central_size = central.len();
    bytes.extend(central);
    for record in &mut records {
        record.central += central_start;
    }
    let count = items.len();
    let zip64_end = (force_zip64 || count >= usize::from(u16::MAX)).then(|| {
        let offset = bytes.len();
        bytes.extend(b"PK\x06\x06");
        put64(&mut bytes, 44);
        put16(&mut bytes, 45);
        put16(&mut bytes, 45);
        put32(&mut bytes, 0);
        put32(&mut bytes, 0);
        put64(&mut bytes, count as u64);
        put64(&mut bytes, count as u64);
        put64(&mut bytes, central_size as u64);
        put64(&mut bytes, central_start as u64);
        bytes.extend(b"PK\x06\x07");
        put32(&mut bytes, 0);
        put64(&mut bytes, offset as u64);
        put32(&mut bytes, 1);
        offset
    });
    let end = bytes.len();
    bytes.extend(b"PK\x05\x06");
    for field in [
        0,
        0,
        u16::try_from(count).unwrap_or(u16::MAX),
        u16::try_from(count).unwrap_or(u16::MAX),
    ] {
        put16(&mut bytes, field);
    }
    put32(&mut bytes, central_size as u32);
    put32(&mut bytes, central_start as u32);
    put16(&mut bytes, 0);
    Fixture {
        bytes,
        records,
        zip64_end,
        end,
    }
}

fn root_entries(path: &Path) -> BTreeSet<String> {
    fs::read_dir(path)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect()
}

fn write_fixture(base: &Path, extension: &str, fixture: &Fixture) -> std::path::PathBuf {
    let source = base.join(format!("package.{extension}"));
    fs::write(&source, &fixture.bytes).unwrap();
    source
}

fn reject(fixture: &Fixture) -> ArchiveError {
    let temp = tempfile::tempdir().unwrap();
    let source = write_fixture(temp.path(), "zip", fixture);
    let error = extract_archive(&source, &temp.path().join("dest")).unwrap_err();
    assert_eq!(fs::read(source).unwrap(), fixture.bytes);
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["package.zip".to_owned()])
    );
    error
}

#[test]
fn streamed_descriptor_fixtures_extract() {
    for method in [Method::Store, Method::Deflate] {
        for signed in [false, true] {
            for descriptor in [Descriptor::Classic { signed }, Descriptor::Wide { signed }] {
                let temp = tempfile::tempdir().unwrap();
                let mut member = Member::new("workflow.json", PAYLOAD);
                member.method = method;
                member.descriptor = Some(descriptor);
                let source = write_fixture(temp.path(), "zip", &archive(&[member]));
                let destination = temp.path().join("output");
                extract_archive(&source, &destination).unwrap();
                assert_eq!(
                    fs::read(destination.join("workflow.json")).unwrap(),
                    PAYLOAD
                );
                assert_eq!(
                    root_entries(temp.path()),
                    BTreeSet::from(["output".into(), "package.zip".into()])
                );
            }
        }
    }
}

#[test]
fn signatureless_descriptors_accept_crc_equal_to_signature() {
    let bytes = [0xac, 0x0a, 0x7a, 0xd5];
    assert_eq!(crc32(&bytes), 0x0807_4b50);
    for descriptor in [
        Descriptor::Classic { signed: false },
        Descriptor::Wide { signed: false },
    ] {
        let temp = tempfile::tempdir().unwrap();
        let mut member = Member::new("asset", &bytes);
        member.descriptor = Some(descriptor);
        let source = write_fixture(temp.path(), "zip", &archive(&[member]));
        let output = temp.path().join("output");
        extract_archive(&source, &output).unwrap();
        assert_eq!(fs::read(output.join("asset")).unwrap(), bytes);
    }
}

#[test]
fn mismatched_and_truncated_descriptors_clean_staging() {
    for descriptor in [
        Descriptor::Classic { signed: true },
        Descriptor::Wide { signed: true },
    ] {
        let mut member = Member::new("workflow.json", PAYLOAD);
        member.descriptor = Some(descriptor);
        let mut mismatch = archive(std::slice::from_ref(&member));
        mismatch.bytes[mismatch.records[0].descriptor + 4] ^= 1;
        assert!(matches!(reject(&mismatch), ArchiveError::InvalidArchive));
        let mut truncated = archive(&[member]);
        let central = truncated.records[0].central;
        truncated.bytes.remove(central - 1);
        replace32(
            &mut truncated.bytes,
            truncated.end - 1 + 16,
            (central - 1) as u32,
        );
        assert!(matches!(reject(&truncated), ArchiveError::InvalidArchive));
    }
}

fn multi_chunk_payload() -> Vec<u8> {
    let mut state = 0x9f34_bc12u32;
    (0..131_072)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            state as u8
        })
        .collect()
}

#[test]
fn ordinary_archives_stream_multichunk_payloads_and_empty_deflate_directories() {
    let bytes = multi_chunk_payload();
    for extension in ["nokopkg", "rielapkg", "zip"] {
        for method in [Method::Store, Method::Deflate] {
            let temp = tempfile::tempdir().unwrap();
            let mut file = Member::new("package/data", &bytes);
            file.method = method;
            file.unix_mode = Some(0o107751);
            let mut dir = Member::new("empty/", b"");
            dir.method = Method::Deflate;
            let fixture = archive(&[file, dir]);
            assert!(fixture.records[0].packed > 32 * 1024);
            let source = write_fixture(temp.path(), extension, &fixture);
            let output = temp.path().join("output");
            extract_archive(&source, &output).unwrap();
            assert_eq!(fs::read(output.join("package/data")).unwrap(), bytes);
            assert_eq!(
                fs::metadata(output.join("package/data"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o7777,
                0o751
            );
            assert_eq!(
                fs::metadata(output.join("empty"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o755
            );
        }
    }
}

#[test]
fn pack_and_extract_round_trip_and_never_overwrite() {
    let temp = tempfile::tempdir().unwrap();
    let source = temp.path().canonicalize().unwrap().join("source");
    fs::create_dir(&source).unwrap();
    fs::create_dir(source.join("nested")).unwrap();
    fs::create_dir(source.join("empty")).unwrap();
    let path = source.join("nested/file.txt");
    fs::write(&path, b"round trip\n").unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o751)).unwrap();
    let archive = temp.path().join("package.nokopkg");
    pack_archive(&source, &archive).unwrap();
    let archived = fs::read(&archive).unwrap();
    assert!(pack_archive(&source, &archive).is_err());
    assert_eq!(fs::read(&archive).unwrap(), archived);
    let destination = temp.path().join("output");
    extract_archive(&archive, &destination).unwrap();
    assert_eq!(
        fs::read(destination.join("nested/file.txt")).unwrap(),
        b"round trip\n"
    );
    assert!(destination.join("empty").is_dir());
    assert_eq!(
        fs::metadata(destination.join("nested/file.txt"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o751
    );
    assert!(extract_archive(&archive, &destination).is_err());
    assert_eq!(
        fs::read(destination.join("nested/file.txt")).unwrap(),
        b"round trip\n"
    );
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["source".into(), "output".into(), "package.nokopkg".into()])
    );
}

#[test]
fn deflate_packer_writes_multichunk_and_empty_files() {
    let temp = tempfile::tempdir().unwrap();
    let source = temp.path().canonicalize().unwrap().join("source");
    fs::create_dir(&source).unwrap();
    let payload = multi_chunk_payload();
    fs::write(source.join("a-data"), &payload).unwrap();
    fs::write(source.join("b-empty"), []).unwrap();
    let archive = temp.path().join("deflated.zip");
    pack_archive_with_method(&source, &archive, ArchiveMethod::Deflate).unwrap();
    let packed = fs::read(&archive).unwrap();
    assert_eq!(&packed[8..10], &8u16.to_le_bytes());
    let compressed = u32::from_le_bytes(packed[18..22].try_into().unwrap());
    assert!(compressed > 32 * 1024);
    let destination = temp.path().join("output");
    extract_archive(&archive, &destination).unwrap();
    assert_eq!(fs::read(destination.join("a-data")).unwrap(), payload);
    assert!(fs::read(destination.join("b-empty")).unwrap().is_empty());
}

#[test]
fn malformed_paths_and_file_types_rejected() {
    for name in [
        "../escape.txt",
        "/absolute",
        "C:\\drive",
        "nested//bad",
        ".",
    ] {
        assert!(matches!(
            reject(&archive(&[Member::new(name, b"x")])),
            ArchiveError::InvalidArchive
        ));
    }
    let mut special = Member::new("symlink", b"x");
    special.unix_mode = Some(0o120777);
    assert!(matches!(
        reject(&archive(&[special])),
        ArchiveError::InvalidArchive
    ));

    let temp = tempfile::tempdir().unwrap();
    let source = temp.path().canonicalize().unwrap().join("source");
    fs::create_dir(&source).unwrap();
    symlink("missing", source.join("link")).unwrap();
    assert!(pack_archive(&source, &temp.path().join("output.zip")).is_err());
    assert_eq!(root_entries(temp.path()), BTreeSet::from(["source".into()]));
    let source_alias = temp.path().join("source-alias");
    symlink(&source, &source_alias).unwrap();
    assert!(pack_archive(&source_alias, &temp.path().join("output.zip")).is_err());
    fs::remove_file(source_alias).unwrap();
    let real = write_fixture(temp.path(), "zip", &archive(&[Member::new("asset", b"x")]));
    let linked = temp.path().join("linked.zip");
    symlink(real, &linked).unwrap();
    assert!(extract_archive(&linked, &temp.path().join("output")).is_err());
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["source".into(), "package.zip".into(), "linked.zip".into()])
    );
}

#[test]
fn duplicate_nfc_leaves_and_implicit_parent_spellings_fail_closed() {
    for names in [
        ["caf\u{e9}.txt", "cafe\u{301}.txt"],
        ["caf\u{e9}/a", "cafe\u{301}/b"],
    ] {
        let fixture = archive(&[Member::new(names[0], b"a"), Member::new(names[1], b"b")]);
        match reject(&fixture) {
            ArchiveError::DuplicateNormalizedPath {
                normalized,
                first_raw,
                second_raw,
            } => {
                assert_eq!(normalized, first_raw);
                assert_ne!(first_raw, second_raw);
                assert!(first_raw.starts_with("caf\u{e9}"));
                assert!(second_raw.starts_with("cafe\u{301}"));
            }
            error => panic!("expected duplicate normalization error, got {error}"),
        }
    }
}

#[test]
fn case_aliases_never_merge_on_the_destination_volume() {
    let temp = tempfile::tempdir().unwrap();
    let upper = temp.path().join("CaseProbe");
    fs::create_dir(&upper).unwrap();
    let case_insensitive = temp.path().join("caseprobe").exists();
    fs::remove_dir(upper).unwrap();
    let fixture = archive(&[Member::new("Cases/a", b"a"), Member::new("cases/b", b"b")]);
    let source = write_fixture(temp.path(), "zip", &fixture);
    let output = temp.path().join("output");
    let result = extract_archive(&source, &output);
    if case_insensitive {
        assert!(result.is_err());
        assert_eq!(
            root_entries(temp.path()),
            BTreeSet::from(["package.zip".into()])
        );
    } else {
        result.unwrap();
        assert_eq!(fs::read(output.join("Cases/a")).unwrap(), b"a");
        assert_eq!(fs::read(output.join("cases/b")).unwrap(), b"b");
    }
}

#[test]
fn crc_and_understated_deflate_output_are_rejected() {
    let mut crc = archive(&[Member::new("data", PAYLOAD)]);
    crc.bytes[34] ^= 1;
    assert!(matches!(reject(&crc), ArchiveError::InvalidArchive));
    let content = vec![b'x'; 1024 * 1024];
    let mut short = Member::new("data", &content);
    short.method = Method::Deflate;
    short.declared = Some(1);
    assert!(matches!(
        reject(&archive(&[short])),
        ArchiveError::LimitExceeded
    ));
}

#[test]
fn short_store_payload_with_matching_crc_is_rejected() {
    let mut fixture = archive(&[Member::new("data", PAYLOAD)]);
    let exact_archive = fixture.bytes.clone();
    let record = &fixture.records[0];
    let offsets = [record.local + 22, record.central + 24];
    let exact_length = PAYLOAD.len() as u32;
    for offset in offsets {
        replace32(&mut fixture.bytes, offset, exact_length + 1);
    }
    assert!(matches!(reject(&fixture), ArchiveError::InvalidArchive));

    for offset in offsets {
        replace32(&mut fixture.bytes, offset, exact_length);
    }
    assert_eq!(fixture.bytes, exact_archive);
    let temp = tempfile::tempdir().unwrap();
    let source = write_fixture(temp.path(), "zip", &fixture);
    let output = temp.path().join("output");
    extract_archive(&source, &output).unwrap();
    assert_eq!(fs::read(output.join("data")).unwrap(), PAYLOAD);
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["output".into(), "package.zip".into()])
    );
}

#[test]
fn central_local_and_payload_reads_respect_physical_ranges() {
    let items = [Member::new("first", b"one"), Member::new("second", b"two")];
    let mut bad_central = archive(&items);
    let first = bad_central.records[0].central;
    bad_central.bytes[first + 32..first + 34].copy_from_slice(&u16::MAX.to_le_bytes());
    assert!(matches!(reject(&bad_central), ArchiveError::InvalidArchive));

    let mut duplicate_offset = archive(&items);
    let second = duplicate_offset.records[1].central;
    replace32(&mut duplicate_offset.bytes, second + 42, 0);
    assert!(matches!(
        reject(&duplicate_offset),
        ArchiveError::InvalidArchive
    ));

    let mut overlap = archive(&items);
    let first = &overlap.records[0];
    replace32(&mut overlap.bytes, first.local + 18, 4);
    replace32(&mut overlap.bytes, first.central + 20, 4);
    assert!(matches!(reject(&overlap), ArchiveError::InvalidArchive));

    let mut local_into_central = archive(&items);
    let second = &local_into_central.records[1];
    replace32(
        &mut local_into_central.bytes,
        second.central + 42,
        second.central as u32,
    );
    assert!(matches!(
        reject(&local_into_central),
        ArchiveError::InvalidArchive
    ));

    let mut missing_comment = archive(&items);
    missing_comment.bytes[missing_comment.end + 20..].copy_from_slice(&1u16.to_le_bytes());
    assert!(matches!(
        reject(&missing_comment),
        ArchiveError::InvalidArchive
    ));
}

#[test]
fn zip64_directory_count_65536_extracts_and_repacks() {
    let count = 65_536;
    let entries: Vec<_> = (0..count)
        .map(|index| Member::new(format!("entry-{index:05}/"), b""))
        .collect();
    let mut fixture = archive(&entries);
    let record = fixture.zip64_end.unwrap();
    let original = fixture.bytes[record + 24..record + 40].to_vec();
    for index in [record + 24, record + 32] {
        fixture.bytes[index..index + 8].copy_from_slice(&100_001u64.to_le_bytes());
    }
    assert!(matches!(reject(&fixture), ArchiveError::LimitExceeded));
    fixture.bytes[record + 24..record + 40].copy_from_slice(&original);
    fixture.bytes[record + 16] = 1;
    assert!(matches!(reject(&fixture), ArchiveError::InvalidArchive));
    fixture.bytes[record + 16] = 0;

    let temp = tempfile::tempdir().unwrap();
    let source = write_fixture(temp.path(), "zip", &fixture);
    let output = temp.path().join("output");
    extract_archive(&source, &output).unwrap();
    assert_eq!(fs::read_dir(&output).unwrap().count(), count);
    assert!(output.join("entry-65535").is_dir());
    let repacked = temp.path().join("repacked.nokopkg");
    pack_archive(&output, &repacked).unwrap();
    let repacked = fs::read(repacked).unwrap();
    let end = repacked.len() - 98;
    assert_eq!(&repacked[end..end + 4], b"PK\x06\x06");
    assert_eq!(
        u64::from_le_bytes(repacked[end + 32..end + 40].try_into().unwrap()),
        count as u64
    );
}

#[test]
fn ignored_metadata_is_verified_without_removing_nested_assets() {
    let members = [
        Member::new("__MACOSX/data", b"ignored"),
        Member::new("nested/.DS_Store", b"nested file"),
    ];
    let mut fixture = archive(&members);
    let temp = tempfile::tempdir().unwrap();
    let source = write_fixture(temp.path(), "zip", &fixture);
    let output = temp.path().join("out");
    extract_archive(&source, &output).unwrap();
    assert_eq!(root_entries(&output), BTreeSet::from(["nested".into()]));
    assert_eq!(
        fs::read(output.join("nested/.DS_Store")).unwrap(),
        b"nested file"
    );
    let first = &fixture.records[0];
    fixture.bytes[first.local + 30 + members[0].name.len()] ^= 1;
    assert!(matches!(reject(&fixture), ArchiveError::InvalidArchive));
}

#[test]
fn zip64_central_entry_resolves_values_in_wire_order() {
    let mut fixture = archive(&[Member::new("asset", b"contents")]);
    let central = fixture.records[0].central;
    let mut body = Vec::new();
    put16(&mut body, 1);
    put16(&mut body, 28);
    put64(&mut body, 8); // Uncompressed.
    put64(&mut body, 8); // Compressed.
    put64(&mut body, 0); // Local offset.
    put32(&mut body, 0); // Disk.
    let extra_len = body.len() as u16;
    fixture.bytes.splice(fixture.end..fixture.end, body);
    fixture.bytes[central + 30..central + 32].copy_from_slice(&extra_len.to_le_bytes());
    fixture.bytes[central + 34..central + 36].copy_from_slice(&u16::MAX.to_le_bytes());
    for field in [20, 24, 42] {
        replace32(&mut fixture.bytes, central + field, u32::MAX);
    }
    let extra = fixture.end;
    fixture.end += usize::from(extra_len);
    replace32(
        &mut fixture.bytes,
        fixture.end + 12,
        (fixture.end - central) as u32,
    );
    let temp = tempfile::tempdir().unwrap();
    let source = write_fixture(temp.path(), "zip", &fixture);
    let output = temp.path().join("output");
    extract_archive(&source, &output).unwrap();
    assert_eq!(fs::read(output.join("asset")).unwrap(), b"contents");

    replace32(&mut fixture.bytes, extra + 28, 1);
    assert!(matches!(reject(&fixture), ArchiveError::InvalidArchive));
    replace32(&mut fixture.bytes, extra + 28, 0);
    fixture.bytes[extra + 2..extra + 4].copy_from_slice(&29u16.to_le_bytes());
    assert!(matches!(reject(&fixture), ArchiveError::InvalidArchive));
}

#[test]
fn readonly_directory_metadata_is_preserved_and_failed_publication_cleans_staging() {
    let temp = tempfile::tempdir().unwrap();
    let output = temp.path().join("output");
    let mut readonly = Member::new("readonly/", b"");
    readonly.unix_mode = Some(0o045555);
    let mut no_owner_bits = Member::new("readonly/private", b"owner only");
    no_owner_bits.unix_mode = Some(0o100000);
    let fixture = archive(&[readonly, no_owner_bits, Member::new("default", b"plain")]);
    let source = write_fixture(temp.path(), "zip", &fixture);
    fs::create_dir(&output).unwrap();
    assert!(extract_archive(&source, &output).is_err());
    assert!(root_entries(&output).is_empty());
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["output".into(), "package.zip".into()])
    );

    fs::remove_dir(&output).unwrap();
    extract_archive(&source, &output).unwrap();
    let mode = |name: &str| {
        fs::metadata(output.join(name))
            .unwrap()
            .permissions()
            .mode()
            & 0o7777
    };
    assert_eq!(mode("readonly"), 0o555);
    assert_eq!(mode("readonly/private"), 0o400);
    assert_eq!(mode("default"), 0o644);
    fs::set_permissions(output.join("readonly"), fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn package_root_rejects_missing_and_ambiguous_layouts_without_publication() {
    use noko_pkg::archive::extract_package_archive;
    let temp = tempfile::tempdir().unwrap();
    let output = temp.path().join("output");
    let missing = archive(&[Member::new("wrapped/no-manifest", b"missing")]);
    let source = write_fixture(temp.path(), "zip", &missing);
    assert!(matches!(
        extract_package_archive(&source, &output),
        Err(ArchiveError::MissingPackageRoot)
    ));
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["package.zip".into()])
    );

    let ambiguous = archive(&[
        Member::new("a/noko-package.json", b"workflow"),
        Member::new("b/noko-plugin.toml", b"plugin"),
    ]);
    let source = write_fixture(temp.path(), "zip", &ambiguous);
    assert!(matches!(
        extract_package_archive(&source, &output),
        Err(ArchiveError::AmbiguousPackageRoot)
    ));
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["package.zip".into()])
    );
}

#[test]
fn declared_per_entry_budget_precedes_staging() {
    use noko_pkg::archive::MAX_ENTRY_BYTES;

    let mut member = Member::new("asset", b"short");
    member.method = Method::Deflate;
    member.declared = Some((MAX_ENTRY_BYTES + 1) as u32);
    let fixture = archive(&[member]);
    let temp = tempfile::tempdir().unwrap();
    let source = write_fixture(temp.path(), "zip", &fixture);
    assert!(matches!(
        extract_archive(&source, &temp.path().join("missing").join("output")),
        Err(ArchiveError::LimitExceeded)
    ));
    assert!(matches!(
        extract_archive(&source, &temp.path().join("output")),
        Err(ArchiveError::LimitExceeded)
    ));
    assert_eq!(
        root_entries(temp.path()),
        BTreeSet::from(["package.zip".into()])
    );
    assert_eq!(fs::read(source).unwrap(), fixture.bytes);
}

#[test]
fn zip64_resolves_both_classic_count_sentinel_orders() {
    let mut classic = archive(&[Member::new("asset", PAYLOAD)]);
    classic.bytes[classic.end + 8..classic.end + 10].copy_from_slice(&2u16.to_le_bytes());
    assert!(matches!(reject(&classic), ArchiveError::InvalidArchive));

    for (disk, total) in [(u16::MAX, 1u16), (1u16, u16::MAX)] {
        let mut fixture = archive_with_end(&[Member::new("asset", PAYLOAD)], true);
        let temp = tempfile::tempdir().unwrap();
        let output = temp.path().join("output");

        // Only literal fields must match their corresponding ZIP64 values.
        let bad_disk = if disk == u16::MAX { disk } else { 2 };
        let bad_total = if total == u16::MAX { total } else { 2 };
        fixture.bytes[fixture.end + 8..fixture.end + 10].copy_from_slice(&bad_disk.to_le_bytes());
        fixture.bytes[fixture.end + 10..fixture.end + 12].copy_from_slice(&bad_total.to_le_bytes());
        let source = write_fixture(temp.path(), "zip", &fixture);
        assert!(matches!(
            extract_archive(&source, &output),
            Err(ArchiveError::InvalidArchive)
        ));
        assert_eq!(
            root_entries(temp.path()),
            BTreeSet::from(["package.zip".into()])
        );
        assert_eq!(fs::read(&source).unwrap(), fixture.bytes);

        fixture.bytes[fixture.end + 8..fixture.end + 10].copy_from_slice(&disk.to_le_bytes());
        fixture.bytes[fixture.end + 10..fixture.end + 12].copy_from_slice(&total.to_le_bytes());
        fs::write(&source, &fixture.bytes).unwrap();
        extract_archive(&source, &output).unwrap();
        assert_eq!(fs::read(output.join("asset")).unwrap(), PAYLOAD);
        assert_eq!(
            root_entries(temp.path()),
            BTreeSet::from(["output".into(), "package.zip".into()])
        );
    }
}

#[test]
fn ordinary_local_tuples_reject_independent_header_disagreement() {
    let mut member = Member::new("asset", PAYLOAD);
    member.method = Method::Deflate;
    let temp = tempfile::tempdir().unwrap();
    let fixture = archive(std::slice::from_ref(&member));
    let source = write_fixture(temp.path(), "zip", &fixture);
    let output = temp.path().join("output");
    extract_archive(&source, &output).unwrap();
    assert_eq!(fs::read(output.join("asset")).unwrap(), PAYLOAD);

    for (offset, value) in [
        (14, crc32(PAYLOAD) ^ 1),
        (18, fixture.records[0].packed - 1),
        (22, PAYLOAD.len() as u32 + 1),
    ] {
        let mut altered = archive(std::slice::from_ref(&member));
        replace32(&mut altered.bytes, altered.records[0].local + offset, value);
        assert!(matches!(reject(&altered), ArchiveError::InvalidArchive));
    }
}

#[test]
fn streamed_local_tuples_accept_exact_nonzero_and_reject_mixed_placeholders() {
    for descriptor in [
        Descriptor::Classic { signed: true },
        Descriptor::Wide { signed: false },
    ] {
        let mut member = Member::new("asset", PAYLOAD);
        member.method = Method::Deflate;
        member.descriptor = Some(descriptor);

        // Resolve to a mix of zero placeholders and one exact local field.
        // Preserve the original valid central tuple and descriptor.
        let mut fixture = archive(&[member]);
        replace32(&mut fixture.bytes, 14, crc32(PAYLOAD));
        assert!(matches!(reject(&fixture), ArchiveError::InvalidArchive));

        let record = &fixture.records[0];
        match descriptor {
            Descriptor::Classic { .. } => {
                replace32(&mut fixture.bytes, 18, record.packed);
                replace32(&mut fixture.bytes, 22, PAYLOAD.len() as u32);
            }
            Descriptor::Wide { .. } => {
                let first = 30 + "asset".len() + 4;
                let second = first + 8;
                fixture.bytes[first..second].copy_from_slice(&(PAYLOAD.len() as u64).to_le_bytes());
                fixture.bytes[second..second + 8]
                    .copy_from_slice(&u64::from(record.packed).to_le_bytes());
            }
        }
        let temp = tempfile::tempdir().unwrap();
        let source = write_fixture(temp.path(), "zip", &fixture);
        let output = temp.path().join("output");
        extract_archive(&source, &output).unwrap();
        assert_eq!(fs::read(output.join("asset")).unwrap(), PAYLOAD);
        assert_eq!(
            root_entries(temp.path()),
            BTreeSet::from(["output".into(), "package.zip".into()])
        );
    }
}
