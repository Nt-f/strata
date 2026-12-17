//! strata-fast: hot paths of the Strata PC pipeline, called by the Python stages via subprocess.
//!
//!   strata-fast fuse-lidar JOB.bin OUT.bin
//!
//! Job / output formats are documented in `fuse.rs`; ingest.py writes the job and reads the result.
mod fuse;

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    let r = match args.get(1).map(String::as_str) {
        Some("fuse-lidar") if args.len() == 4 => fuse::run(&args[2], &args[3]),
        Some("--version") => {
            println!("strata-fast {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        _ => Err("usage: strata-fast fuse-lidar JOB.bin OUT.bin".into()),
    };
    match r {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("strata-fast: {e}");
            ExitCode::FAILURE
        }
    }
}
