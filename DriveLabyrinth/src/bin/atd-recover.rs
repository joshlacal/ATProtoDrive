//! Standalone disaster recovery. Never accept a recovery code in an argument.
use drive_labyrinth::recovery::recover;
use std::{
    env,
    ffi::OsStr,
    io::{self, BufRead, IsTerminal, Read},
    path::Path,
    process::ExitCode,
};
use zeroize::Zeroizing;

const HELP: &str = "ATProtoDrive offline recovery

  atd-recover verify BACKUP.atdlock
  atd-recover extract BACKUP.atdlock NEW_DIRECTORY

Check the entire backup before extracting current files and folders.
For previous versions, Trash or repository packages, use ATProtoDrive.
The destination must be new. Extracted files will be readable on disk.

Enter the separate 40-character code at the hidden prompt.
For a non-interactive pipe, add --code-stdin before the command.
Never put the code in the command line.";

fn run() -> io::Result<()> {
    let mut args = env::args_os().skip(1).peekable();
    if args.peek().is_none_or(|v| v == "--help" || v == "-h") {
        println!("{HELP}");
        return Ok(());
    }
    let piped = args.next_if(|v| v == "--code-stdin").is_some();
    let args: Vec<_> = args.collect();
    let (input, output) = match args.as_slice() {
        [mode, file] if mode == OsStr::new("verify") => (Path::new(file), None),
        [mode, file, dir] if mode == OsStr::new("extract") => {
            (Path::new(file), Some(Path::new(dir)))
        }
        _ => return Err(io::Error::new(io::ErrorKind::InvalidInput, HELP)),
    };
    let mut code = Zeroizing::new(String::new());
    if piped {
        if io::stdin().is_terminal() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Remove --code-stdin to use a terminal",
            ));
        }
        io::stdin().lock().take(257).read_line(&mut code)?;
    } else {
        *code = rpassword::prompt_password("Recovery code (hidden)  ")?;
    }
    let report = recover(input, code.trim().as_bytes(), output)?;
    println!(
        "Verified {} item{}. {} {} current file{} and {} folder{} ({} bytes).",
        report.items,
        plural(report.items),
        if output.is_some() {
            "Extracted"
        } else {
            "Found"
        },
        report.files,
        plural(report.files),
        report.folders,
        plural(report.folders),
        report.bytes
    );
    Ok(())
}

fn plural(count: usize) -> &'static str {
    if count == 1 { "" } else { "s" }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("Recovery stopped. {error}");
            ExitCode::FAILURE
        }
    }
}
