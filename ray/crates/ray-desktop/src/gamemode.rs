//! Optional runtime Feral Interactive GameMode (`libgamemode.so.0`) integration for Linux / SteamOS
//! handhelds (Steam Deck, Legion Go S, ROG Ally). Resolved dynamically via `dlopen` so there is
//! zero hard link dependency on distributions without GameMode installed.

#[cfg(target_os = "linux")]
pub struct GameModeGuard {
    dl: *mut libc::c_void,
    end_fn: Option<unsafe extern "C" fn() -> libc::c_int>,
    active: bool,
}

#[cfg(target_os = "linux")]
unsafe impl Send for GameModeGuard {}

#[cfg(target_os = "linux")]
impl GameModeGuard {
    pub fn acquire() -> Self {
        type StartEndFn = unsafe extern "C" fn() -> libc::c_int;
        unsafe {
            let mut dl = libc::dlopen(
                c"libgamemode.so.0".as_ptr(),
                libc::RTLD_NOW | libc::RTLD_LOCAL,
            );
            if dl.is_null() {
                dl = libc::dlopen(
                    c"libgamemodeauto.so.0".as_ptr(),
                    libc::RTLD_NOW | libc::RTLD_LOCAL,
                );
            }
            if dl.is_null() {
                return Self {
                    dl: std::ptr::null_mut(),
                    end_fn: None,
                    active: false,
                };
            }
            let mut start_sym = libc::dlsym(dl, c"real_gamemode_request_start".as_ptr());
            if start_sym.is_null() {
                start_sym = libc::dlsym(dl, c"gamemode_request_start".as_ptr());
            }
            let mut end_sym = libc::dlsym(dl, c"real_gamemode_request_end".as_ptr());
            if end_sym.is_null() {
                end_sym = libc::dlsym(dl, c"gamemode_request_end".as_ptr());
            }
            if start_sym.is_null() {
                libc::dlclose(dl);
                return Self {
                    dl: std::ptr::null_mut(),
                    end_fn: None,
                    active: false,
                };
            }
            let start_fn: StartEndFn = std::mem::transmute(start_sym);
            let end_fn: Option<StartEndFn> = if end_sym.is_null() {
                None
            } else {
                Some(std::mem::transmute(end_sym))
            };
            let active = start_fn() == 0;
            Self { dl, end_fn, active }
        }
    }
}

#[cfg(target_os = "linux")]
impl Drop for GameModeGuard {
    fn drop(&mut self) {
        unsafe {
            if self.active {
                if let Some(end_fn) = self.end_fn {
                    let _ = end_fn();
                }
            }
            if !self.dl.is_null() {
                libc::dlclose(self.dl);
                self.dl = std::ptr::null_mut();
            }
        }
    }
}

#[cfg(not(target_os = "linux"))]
pub struct GameModeGuard;

#[cfg(not(target_os = "linux"))]
impl GameModeGuard {
    pub fn acquire() -> Self {
        Self
    }
}
