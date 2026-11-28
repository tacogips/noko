#![forbid(unsafe_code)]

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env = std::env::vars().collect();
    let response = noko_plugin_gdocs_cli::run(
        noko_plugin_gdocs_core::DocProduct::Sheets,
        noko_plugin_gdocs_core::DocRole::Writer,
        &args,
        &env,
    );
    println!("{}", response.output);
    std::process::exit(response.exit_code);
}
