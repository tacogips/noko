#![forbid(unsafe_code)]

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = noko_plugin_x_cli::run(noko_plugin_x_cli::Tier::Writer, &args);
    if result.code == 0 {
        println!("{}", result.output);
    } else {
        eprintln!("{}", result.output);
    }
    std::process::exit(result.code);
}
