mod audio_out;
mod cli;
mod gamemode;
mod gpu_postfx;
mod gui;
mod settings;
mod theme;
mod video_dec;

#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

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
    let raw_args: Vec<String> = std::env::args().collect();
    let initial_target = if raw_args.len() == 2 {
        let a = &raw_args[1];
        let lower = a.to_ascii_lowercase();
        if !a.starts_with('-') && (lower.starts_with("nx18beam://") || lower.ends_with(".nx")) {
            Some(a.clone())
        } else {
            None
        }
    } else {
        None
    };

    if raw_args.len() > 1 && initial_target.is_none() {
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
    if let Err(err) = gui::run_gui(initial_target) {
        eprintln!("Error: {err:#}");
        std::process::exit(1);
    }
}
