//! What everything that talks to a network shares.
//!
//! Requests can take many seconds, so they run without the daemon's state
//! lock.  Their results are merged into the stores in one short step under
//! `store_guard`, which every other access to the stores holds as well.

use std::path::Path;
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::time::Duration;

/// HTTP client that gives up instead of hanging on a dead connection.
pub fn agent() -> &'static ureq::Agent {
    static AGENT: OnceLock<ureq::Agent> = OnceLock::new();
    AGENT.get_or_init(|| {
        ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(10))
            .timeout_read(Duration::from_secs(30))
            .timeout_write(Duration::from_secs(30))
            .user_agent(concat!("emacs-os/", env!("CARGO_PKG_VERSION")))
            .try_proxy_from_env(true)
            .build()
    })
}

static STORES: Mutex<()> = Mutex::new(());

/// Serialize read-modify-write access to the files in the user's enclaves.
pub fn lock_stores() -> MutexGuard<'static, ()> {
    STORES.lock().unwrap_or_else(|e| e.into_inner())
}

/// Like `lock_stores`, for code that started before it had the lock: the user
/// may have signed out, which deletes META_DIR, in the meantime.
pub fn store_guard(meta_dir: &Path) -> Result<MutexGuard<'static, ()>, String> {
    let guard = lock_stores();
    if meta_dir.is_dir() {
        Ok(guard)
    } else {
        Err("The session was closed before this finished".into())
    }
}
