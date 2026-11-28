#![forbid(unsafe_code)]

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let metadata = (|| {
        let mut metadata = Vec::new();
        metadata.extend(noko_plugin_wrike_read::metadata()?);
        metadata.extend(noko_plugin_wrike_write::metadata()?);
        metadata.extend(noko_plugin_wrike_admin::metadata()?);
        Ok::<_, Box<dyn std::error::Error>>(metadata)
    })();
    let code = match metadata {
        Ok(metadata) => noko_plugin_wrike_cli::run(
            "admin",
            &arguments,
            &metadata,
            include_str!("schema.graphql"),
        ),
        Err(_) => {
            eprintln!("Unable to load capability catalog.");
            70
        }
    };
    std::process::exit(code);
}

#[cfg(test)]
mod tests {
    #[test]
    fn embedded_schema_matches_tier() {
        let schema = include_str!("schema.graphql");
        assert!(schema.contains("  deleteTask("));

        assert!(!schema.to_ascii_lowercase().contains(concat!("gate", "way")));
    }
}
