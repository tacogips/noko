//! Production adapter for Notion partial publication failures.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "normalizeAsciiShape",
        kind: AdapterKind::Relational {
            call: normalize_ascii_shape,
            relation: same_result,
            why: "One ASCII text node with a child exercises production rich text and sibling overflow; arbitrary JSON is outside this projection.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "legacyAdmission",
        kind: AdapterKind::Relational {
            call: legacy_admission,
            relation: same_result,
            why: "Synthetic configurations and arguments exercise legacy parser admission; returned values and error messages are outside this projection.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "decodeProperty",
        kind: AdapterKind::Direct {
            call: decode_property,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "deferChildren",
        kind: AdapterKind::Relational {
            call: defer_children,
            relation: same_result,
            why: "A synthetic block tree checks the production deferral decision at the requested path.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "notionBlockChunks",
        kind: AdapterKind::Relational {
            call: notion_block_chunks,
            relation: same_result,
            why: "Synthetic JSON blocks are checked against their actual serialized size and descendant count before invoking the production chunker.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "splitRichText",
        kind: AdapterKind::Direct {
            call: split_rich_text,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "readRequestAccepted",
        kind: AdapterKind::Relational {
            call: read_request_accepted,
            relation: same_result,
            why: "Representative direct read requests exercise UUID, pagination, operation and key checks.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "partialPublishRetryable",
        kind: AdapterKind::Direct {
            call: partial_publish_retryable,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.NotionOps",
        function: "pagePathValid",
        kind: AdapterKind::Relational {
            call: page_path_valid,
            relation: same_result,
            why: "Injected deterministic lookup and creation callbacks exercise path validation without an external provider.",
        },
    },
];

fn normalize_ascii_shape(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["units"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let units = crate::canon::decode_u64(&args["units"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    if units > 200_001 {
        return Err(AdapterError::Domain("fixture size".into()));
    }
    let block = json!({"paragraph": {
        "rich_text": [{"type":"text", "text":{"content":"x".repeat(units as usize)}}],
        "children": [{"paragraph":{}}]
    }});
    let normalized = noko_plugin_notion_write::normalize::normalize_blocks(vec![block])
        .map_err(|err| AdapterError::Rust(err.into()))?;
    let first = normalized
        .first()
        .and_then(|block| block.pointer("/paragraph/rich_text"))
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Rust("missing normalized rich text".into()))?;
    Ok(json!({"blocks":normalized.len().to_string(), "first":first.len().to_string()}))
}

fn legacy_admission(args: &Value) -> Result<Value, AdapterError> {
    let keys = [
        "operation",
        "mixed",
        "rootsValid",
        "knownKeys",
        "required",
        "kindValid",
        "contentValid",
        "pathValid",
        "attachmentsValid",
    ];
    crate::canon::exact_keys(args, &keys).map_err(|err| AdapterError::Decode(err.to_string()))?;
    let operation = args["operation"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("operation".into()))?;
    let flag = |key: &str| {
        args[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let mut config = serde_json::Map::new();
    config.insert("operation".into(), json!(operation));
    if flag("mixed")? {
        config.insert("selection".into(), json!("x"));
    }
    if !flag("rootsValid")? {
        config.insert("localFileRoots".into(), json!([""]));
    }
    let mut arguments = serde_json::Map::new();
    if !flag("knownKeys")? {
        arguments.insert("unknown".into(), json!("x"));
    }
    if operation == "uploadLocalFile" {
        if flag("required")? {
            arguments.insert("path".into(), json!("file"));
        }
        arguments.insert(
            "kind".into(),
            json!(if flag("kindValid")? {
                "image"
            } else {
                "invalid"
            }),
        );
        arguments.insert(
            "contentType".into(),
            json!(if flag("contentValid")? {
                "image/png"
            } else {
                "text/plain"
            }),
        );
    } else if operation == "publishPage" {
        if flag("required")? {
            arguments.insert("children".into(), json!([]));
        }
        arguments.insert("parentId".into(), json!("parent"));
        arguments.insert("title".into(), json!("title"));
        if !flag("pathValid")? {
            arguments.insert("path".into(), json!([""]));
        }
        if !flag("attachmentsValid")? {
            config.insert("allowLocalFileAttachments".into(), json!("invalid"));
        }
    }
    use noko_plugin_notion_write::legacy::{LegacyOperation, parse_legacy};
    let result = match parse_legacy(&config, &arguments) {
        Ok(None) => "none",
        Ok(Some(LegacyOperation::Upload { .. })) => "upload",
        Ok(Some(LegacyOperation::Publish { .. })) => "publish",
        Err(_) => "error",
    };
    Ok(json!(result))
}

fn decode_property(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["input"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let input = args["input"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("input".into()))?;
    Ok(json!(
        noko_plugin_notion_read::formal_hooks::decode_property(input).ok()
    ))
}

fn defer_children(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["depth", "kind", "count", "descendants", "bytes"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let number = |key: &str| {
        crate::canon::decode_u64(&args[key]).map_err(|_| AdapterError::Decode(key.into()))
    };
    let depth = number("depth")?;
    let count = number("count")?;
    let kind = args["kind"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("kind".into()))?;
    if !(1..=3).contains(&depth) || count > 101 || number("descendants")? != count {
        return Err(AdapterError::Domain("unsupported synthetic tree".into()));
    }
    let children = vec![Value::Null; count as usize];
    let bytes = serde_json::to_vec(&children)
        .map_err(|err| AdapterError::Rust(err.to_string()))?
        .len();
    if number("bytes")? != bytes as u64 {
        return Err(AdapterError::Domain("child array size mismatch".into()));
    }
    let mut block = json!({"type":kind, (kind):{"children":children}});
    for _ in 1..depth {
        block = json!({"type":"paragraph", "paragraph":{"children":[block]}});
    }
    let mut blocks = vec![block];
    let queue = noko_plugin_notion_write::chunking::strip_deep_notion_children(&mut blocks);
    Ok(json!(
        queue
            .iter()
            .any(|entry| entry.parent_path.len() == depth as usize)
    ))
}

fn partial_publish_retryable(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["succeeded", "retryable"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let boolean = |key: &str| {
        args[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let result = noko_plugin_notion_write::legacy::publish_failure(
        "synthetic",
        &serde_json::Map::new(),
        "synthetic",
        boolean("succeeded")?,
        boolean("retryable")?,
        None,
        noko_httpx::Outcome::Rejected,
    );
    Ok(json!(result.is_retryable))
}

fn page_path_valid(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["titles"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let titles = args["titles"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("titles".into()))?
        .iter()
        .map(|x| {
            x.as_str()
                .map(str::to_owned)
                .ok_or_else(|| AdapterError::Decode("title".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(json!(
        noko_plugin_notion_write::page_path::ensure_page_path::<()>(
            "root",
            &titles,
            &[],
            |_, _| Ok(None),
            |_, title, _| Ok(title.to_owned())
        )
        .is_ok()
    ))
}
fn same_result(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}

fn read_request_accepted(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(
        args,
        &[
            "search",
            "uuidParsed",
            "knownOperation",
            "knownKeys",
            "pageSize",
            "cursor",
        ],
    )
    .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let boolean = |key: &str| {
        args[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let search = boolean("search")?;
    let uuid_parsed = boolean("uuidParsed")?;
    let known_operation = boolean("knownOperation")?;
    let known_keys = boolean("knownKeys")?;
    let mut fields = serde_json::Map::new();
    if !search {
        fields.insert(
            "id".into(),
            json!(if uuid_parsed {
                "123e4567-e89b-12d3-a456-426614174000"
            } else {
                "invalid"
            }),
        );
    }
    if !known_keys {
        fields.insert("unknown".into(), json!(true));
    }
    if !args["pageSize"].is_null() {
        let size = crate::canon::decode_u64(&args["pageSize"])
            .map_err(|_| AdapterError::Decode("pageSize".into()))?;
        fields.insert("pageSize".into(), json!(size));
    }
    if !args["cursor"].is_null() {
        let cursor = args["cursor"]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("cursor".into()))?;
        fields.insert("startCursor".into(), json!(cursor));
    }
    let op = if !known_operation {
        "unknown"
    } else if search {
        "searchPages"
    } else {
        "blockChildren"
    };
    Ok(json!(
        noko_plugin_notion_read::build_request(op, &fields).is_ok()
    ))
}

fn split_rich_text(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["text"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let text = args["text"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("text".into()))?;
    Ok(json!(noko_plugin_notion_write::chunking::split_rich_text(
        text
    )))
}

fn notion_block_chunks(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["blocks"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let blocks = args["blocks"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("blocks".into()))?;
    let mut actual = Vec::with_capacity(blocks.len());
    for block in blocks {
        crate::canon::exact_keys(block, &["payload", "bytes", "nested"])
            .map_err(|e| AdapterError::Decode(e.to_string()))?;
        let payload = block["payload"]
            .as_str()
            .ok_or_else(|| AdapterError::Decode("payload".into()))?;
        let nested = crate::canon::decode_u64(&block["nested"])
            .map_err(|_| AdapterError::Decode("nested".into()))?;
        let size = crate::canon::decode_u64(&block["bytes"])
            .map_err(|_| AdapterError::Decode("bytes".into()))?;
        if nested > 901 || payload.len() > 399_489 {
            return Err(AdapterError::Domain("fixture size".into()));
        }
        let value = json!({"type":"paragraph", "paragraph":{"children":vec![Value::Null; nested as usize]}, "payload":payload});
        let encoded = serde_json::to_vec(&value).map_err(|e| AdapterError::Rust(e.to_string()))?;
        if encoded.len() as u64 != size {
            return Err(AdapterError::Domain("fixture byte length".into()));
        }
        actual.push(value);
    }
    let result = noko_plugin_notion_write::chunking::notion_block_chunks(actual);
    match result {
        Err(_) => Ok(Value::Null),
        Ok(chunks) => {
            let mut index = 0;
            let mut result = Vec::with_capacity(chunks.len());
            for chunk in chunks {
                let end = index + chunk.len();
                result.push(blocks[index..end].to_vec());
                index = end;
            }
            Ok(json!(result))
        }
    }
}

#[cfg(test)]
mod production_regressions {
    use serde_json::{Value, json};

    #[test]
    fn normalization_is_idempotent_at_rich_text_boundaries() {
        for count in [0, 100, 101] {
            let nodes: Vec<_> = (0..count)
                .map(|_| json!({"type":"text","text":{"content":"a"}}))
                .collect();
            let input = vec![json!({"paragraph": {
                "rich_text": nodes,
                "children": [{"paragraph":{"rich_text":[]}}]
            }})];
            let once = noko_plugin_notion_write::normalize::normalize_blocks(input)
                .expect("valid blocks normalize");
            let twice = noko_plugin_notion_write::normalize::normalize_blocks(once.clone())
                .expect("normalized blocks normalize again");
            assert_eq!(once, twice);
            assert_eq!(once.len(), if count > 100 { 2 } else { 1 });
            if count > 100 {
                assert!(once[0]["paragraph"].get("children").is_some());
                assert!(once[1]["paragraph"].get("children").is_none());
            }
        }
        assert!(noko_plugin_notion_write::normalize::normalize_blocks(vec![Value::Null]).is_err());
    }

    #[test]
    fn stripping_defers_the_entire_subtree_at_the_depth_limit() {
        fn tree(depth: usize) -> Value {
            if depth == 0 {
                json!({"type":"paragraph","paragraph":{}})
            } else {
                json!({"type":"paragraph","paragraph":{"children":[tree(depth - 1)]}})
            }
        }
        for depth in [2, 3, 5] {
            let original = tree(depth);
            let mut blocks = vec![original.clone()];
            let deferred =
                noko_plugin_notion_write::chunking::strip_deep_notion_children(&mut blocks);
            if depth == 2 {
                assert!(deferred.is_empty());
                assert_eq!(blocks, vec![original]);
            } else {
                assert_eq!(deferred.len(), 1);
                assert_eq!(deferred[0].parent_path, vec![0, 0, 0]);
                assert_eq!(deferred[0].children, vec![tree(depth - 3)]);
                assert_eq!(
                    blocks[0]["paragraph"]["children"][0]["paragraph"]["children"][0]["paragraph"]
                        ["children"],
                    json!([])
                );
            }
        }
    }
}
