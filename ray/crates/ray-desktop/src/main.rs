mod audio_out;
mod cli;
mod gui;
mod settings;
mod video_dec;

use clap::Parser;

#[cfg(windows)]
fn hide_console_if_launched_from_explorer() {
    unsafe {
        let mut pids = [0u32; 4];
        let count = windows_sys::Win32::System::Console::GetConsoleProcessList(
            pids.as_mut_ptr(),
            pids.len() as u32,
        );
        if count == 1 {
            windows_sys::Win32::System::Console::FreeConsole();
        }
    }
}

#[cfg(not(windows))]
fn hide_console_if_launched_from_explorer() {}

fn main() {
    if std::env::args_os().len() > 1 {
        let parsed = cli::Cli::parse();
        if let Some(cmd) = parsed.cmd {
            if let Err(err) = cli::run_command(cmd) {
                eprintln!("Error: {err:#}");
                std::process::exit(1);
            }
            return;
        }
    }
    hide_console_if_launched_from_explorer();
    if let Err(err) = gui::run_gui() {
        eprintln!("Error: {err:#}");
        std::process::exit(1);
    }
}
