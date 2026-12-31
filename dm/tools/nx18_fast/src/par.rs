use std::sync::atomic::{AtomicUsize, Ordering};

pub fn default_threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .max(1)
}

/// Work-stealing parallel map preserving output order, using only `std::thread::scope`.
pub fn par_map<T, R, F>(items: &[T], max_threads: usize, f: F) -> Vec<R>
where
    T: Sync,
    R: Send,
    F: Fn(usize, &T) -> R + Sync,
{
    let n = items.len();
    if n == 0 {
        return Vec::new();
    }
    let threads = max_threads.max(1).min(n);
    if threads == 1 || n <= 1 {
        return items.iter().enumerate().map(|(i, x)| f(i, x)).collect();
    }
    let next = AtomicUsize::new(0);
    let mut chunks: Vec<Vec<(usize, R)>> = std::thread::scope(|s| {
        let handles: Vec<_> = (0..threads)
            .map(|_| {
                s.spawn(|| {
                    let mut local = Vec::new();
                    loop {
                        let i = next.fetch_add(1, Ordering::Relaxed);
                        if i >= n {
                            break;
                        }
                        local.push((i, f(i, &items[i])));
                    }
                    local
                })
            })
            .collect();
        let mut out = Vec::with_capacity(handles.len());
        for h in handles {
            match h.join() {
                Ok(chunk) => out.push(chunk),
                Err(e) => std::panic::resume_unwind(e),
            }
        }
        out
    });
    let mut slots: Vec<Option<R>> = (0..n).map(|_| None).collect();
    for chunk in chunks.drain(..) {
        for (i, v) in chunk {
            slots[i] = Some(v);
        }
    }
    slots.into_iter().flatten().collect()
}

/// Work-stealing parallel fallible map preserving output order.
pub fn par_try_map<T, R, E, F>(items: &[T], max_threads: usize, f: F) -> Result<Vec<R>, E>
where
    T: Sync,
    R: Send,
    E: Send,
    F: Fn(usize, &T) -> Result<R, E> + Sync,
{
    let n = items.len();
    if n == 0 {
        return Ok(Vec::new());
    }
    let threads = max_threads.max(1).min(n);
    if threads == 1 || n <= 1 {
        return items.iter().enumerate().map(|(i, x)| f(i, x)).collect();
    }
    let res = par_map(items, threads, f);
    let mut out = Vec::with_capacity(res.len());
    for r in res {
        out.push(r?);
    }
    Ok(out)
}
