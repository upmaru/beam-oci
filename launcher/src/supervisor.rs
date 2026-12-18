use std::io;
use std::process::Command;
use std::sync::atomic::{AtomicI32, Ordering};

static SIGNAL_PIPE_WRITE: AtomicI32 = AtomicI32::new(-1);
static SHUTDOWN_SIGNAL: AtomicI32 = AtomicI32::new(0);

extern "C" fn signal_handler(sig: libc::c_int) {
    if sig == libc::SIGTERM || sig == libc::SIGINT {
        let _ = SHUTDOWN_SIGNAL.compare_exchange(0, sig, Ordering::SeqCst, Ordering::Relaxed);
    }
    let fd = SIGNAL_PIPE_WRITE.load(Ordering::Relaxed);
    if fd >= 0 {
        let byte = (sig & 0xff) as u8;
        unsafe {
            let _ = libc::write(fd, (&byte as *const u8).cast::<libc::c_void>(), 1);
        }
    }
}

struct SignalGuard {
    read_fd: libc::c_int,
    write_fd: libc::c_int,
    prev_chld: libc::sigaction,
    prev_term: libc::sigaction,
    prev_int: libc::sigaction,
}

impl SignalGuard {
    fn install() -> Result<Self, String> {
        let mut fds = [-1 as libc::c_int; 2];
        if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
            return Err(format!(
                "failed to create signal self-pipe: {}",
                io::Error::last_os_error()
            ));
        }

        let read_fd = fds[0];
        let write_fd = fds[1];

        for fd in [read_fd, write_fd] {
            if let Err(err) = set_nonblock_and_cloexec(fd) {
                unsafe {
                    libc::close(read_fd);
                    libc::close(write_fd);
                }
                return Err(err);
            }
        }

        SHUTDOWN_SIGNAL.store(0, Ordering::SeqCst);
        SIGNAL_PIPE_WRITE.store(write_fd, Ordering::SeqCst);

        let mut sa: libc::sigaction = unsafe { std::mem::zeroed() };
        sa.sa_sigaction = signal_handler as usize;
        unsafe {
            libc::sigemptyset(&mut sa.sa_mask);
        }
        sa.sa_flags = libc::SA_RESTART;

        let mut prev_chld: libc::sigaction = unsafe { std::mem::zeroed() };
        let mut prev_term: libc::sigaction = unsafe { std::mem::zeroed() };
        let mut prev_int: libc::sigaction = unsafe { std::mem::zeroed() };

        unsafe {
            if libc::sigaction(libc::SIGCHLD, &sa, &mut prev_chld) != 0
                || libc::sigaction(libc::SIGTERM, &sa, &mut prev_term) != 0
                || libc::sigaction(libc::SIGINT, &sa, &mut prev_int) != 0
            {
                let err = io::Error::last_os_error();
                SIGNAL_PIPE_WRITE.store(-1, Ordering::SeqCst);
                libc::close(read_fd);
                libc::close(write_fd);
                return Err(format!("failed to install signal handlers: {}", err));
            }
        }

        Ok(Self {
            read_fd,
            write_fd,
            prev_chld,
            prev_term,
            prev_int,
        })
    }
}

impl Drop for SignalGuard {
    fn drop(&mut self) {
        unsafe {
            let _ = libc::sigaction(libc::SIGCHLD, &self.prev_chld, std::ptr::null_mut());
            let _ = libc::sigaction(libc::SIGTERM, &self.prev_term, std::ptr::null_mut());
            let _ = libc::sigaction(libc::SIGINT, &self.prev_int, std::ptr::null_mut());
        }
        SIGNAL_PIPE_WRITE.store(-1, Ordering::SeqCst);
        unsafe {
            libc::close(self.read_fd);
            libc::close(self.write_fd);
        }
    }
}

fn set_nonblock_and_cloexec(fd: libc::c_int) -> Result<(), String> {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL);
        if flags < 0 || libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) < 0 {
            return Err(format!(
                "failed to set O_NONBLOCK on signal pipe: {}",
                io::Error::last_os_error()
            ));
        }

        let fd_flags = libc::fcntl(fd, libc::F_GETFD);
        if fd_flags < 0 || libc::fcntl(fd, libc::F_SETFD, fd_flags | libc::FD_CLOEXEC) < 0 {
            return Err(format!(
                "failed to set FD_CLOEXEC on signal pipe: {}",
                io::Error::last_os_error()
            ));
        }
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RunOutcome {
    pub exit_code: i32,
    pub shutdown_signal: Option<i32>,
}

/// Holds process-wide PID 1 signal handlers (`SIGCHLD`, `SIGTERM`, `SIGINT`)
/// and shutdown state across a multi-step startup sequence (`pre_start` tasks
/// followed by the main BEAM process) so shutdown signals arriving between
/// child transitions are never dropped.
pub struct SupervisorSession {
    guard: SignalGuard,
}

impl SupervisorSession {
    pub fn start() -> Result<Self, String> {
        Ok(Self {
            guard: SignalGuard::install()?,
        })
    }

    pub fn shutdown_signal(&self) -> Option<i32> {
        match SHUTDOWN_SIGNAL.load(Ordering::SeqCst) {
            0 => None,
            sig => Some(sig),
        }
    }

    /// Spawns `command`, supervises it with PID 1 zombie reaping (`SIGCHLD`) and
    /// `SIGTERM`/`SIGINT` forwarding, waits for the managed child to terminate,
    /// and returns its exit code along with any shutdown signal received.
    pub fn run(&self, command: &mut Command) -> Result<RunOutcome, String> {
        let child = command
            .spawn()
            .map_err(|err| format!("failed to spawn {:?}: {}", command.get_program(), err))?;
        let managed_pid = child.id() as libc::pid_t;

        // If a shutdown signal arrived just before spawn, forward it immediately.
        if let Some(sig) = self.shutdown_signal() {
            unsafe {
                let _ = libc::kill(managed_pid, sig);
            }
        }

        let outcome = wait_loop(self.guard.read_fd, managed_pid)?;
        // `managed_pid` has already been reaped via waitpid(-1, ...); dropping `child`
        // does not call waitpid in std::process::Child.
        drop(child);
        Ok(outcome)
    }
}

/// Convenience wrapper for supervising a single child process.
pub fn run_supervised(command: &mut Command) -> Result<RunOutcome, String> {
    let session = SupervisorSession::start()?;
    session.run(command)
}

fn wait_loop(read_fd: libc::c_int, managed_pid: libc::pid_t) -> Result<RunOutcome, String> {
    let mut managed_exit: Option<i32> = None;

    loop {
        // 1. Drain pending signals from the self-pipe and forward SIGTERM/SIGINT.
        let mut buf = [0u8; 64];
        loop {
            let n = unsafe {
                libc::read(
                    read_fd,
                    buf.as_mut_ptr().cast::<libc::c_void>(),
                    buf.len(),
                )
            };
            if n > 0 {
                for &sig_byte in &buf[..(n as usize)] {
                    let sig = sig_byte as libc::c_int;
                    if sig == libc::SIGTERM || sig == libc::SIGINT {
                        unsafe {
                            let _ = libc::kill(managed_pid, sig);
                        }
                    }
                }
            } else if n == 0 {
                break;
            } else {
                let err = io::Error::last_os_error();
                if err.raw_os_error() == Some(libc::EINTR) {
                    continue;
                }
                if err.raw_os_error() == Some(libc::EAGAIN)
                    || err.raw_os_error() == Some(libc::EWOULDBLOCK)
                {
                    break;
                }
                return Err(format!("error reading signal pipe: {}", err));
            }
        }

        // 2. Reap all exited children (both managed child and any orphaned zombies).
        loop {
            let mut status: libc::c_int = 0;
            let pid = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
            if pid > 0 {
                if pid == managed_pid {
                    managed_exit = Some(decode_wait_status(status));
                }
                continue;
            } else if pid == 0 {
                break;
            } else {
                let err = io::Error::last_os_error();
                if err.raw_os_error() == Some(libc::EINTR) {
                    continue;
                }
                if err.raw_os_error() == Some(libc::ECHILD) {
                    break;
                }
                return Err(format!("waitpid failed: {}", err));
            }
        }

        if let Some(exit_code) = managed_exit {
            let shutdown_signal = match SHUTDOWN_SIGNAL.load(Ordering::SeqCst) {
                0 => None,
                sig => Some(sig),
            };
            return Ok(RunOutcome {
                exit_code,
                shutdown_signal,
            });
        }

        // 3. Sleep until another signal arrives.
        let mut pfd = libc::pollfd {
            fd: read_fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let rc = unsafe { libc::poll(&mut pfd, 1, -1) };
        if rc < 0 {
            let err = io::Error::last_os_error();
            if err.raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            return Err(format!("poll on signal pipe failed: {}", err));
        }
    }
}

fn decode_wait_status(status: libc::c_int) -> i32 {
    if libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status)
    } else if libc::WIFSIGNALED(status) {
        128 + libc::WTERMSIG(status)
    } else {
        1
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    // Signal handlers are process-global, so serialize supervisor tests.
    static SUPERVISOR_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn propagates_child_exit_code() {
        let _lock = SUPERVISOR_TEST_LOCK.lock().unwrap();
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", "exit 42"]);
        let outcome = run_supervised(&mut cmd).expect("supervised run");
        assert_eq!(outcome.exit_code, 42);
        assert_eq!(outcome.shutdown_signal, None);
    }

    #[test]
    fn forwards_sigterm_and_returns_graceful_exit_code() {
        let _lock = SUPERVISOR_TEST_LOCK.lock().unwrap();
        let pid = std::process::id() as libc::pid_t;

        // Send SIGTERM to ourselves shortly after spawning the child.
        let sender = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(150));
            unsafe {
                libc::kill(pid, libc::SIGTERM);
            }
        });

        let mut cmd = Command::new("/bin/sh");
        cmd.args([
            "-c",
            "trap 'exit 17' TERM; while true; do sleep 0.05; done",
        ]);

        let start = Instant::now();
        let outcome = run_supervised(&mut cmd).expect("supervised sigterm run");
        sender.join().unwrap();

        assert_eq!(
            outcome.exit_code, 17,
            "child should trap forwarded SIGTERM and exit 17"
        );
        assert_eq!(outcome.shutdown_signal, Some(libc::SIGTERM));
        assert!(start.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn reaps_extra_children_without_terminating_managed_child() {
        let _lock = SUPERVISOR_TEST_LOCK.lock().unwrap();

        // Spawn a short-lived sibling child that exits while the managed child is running.
        let orphan_sibling = Command::new("/bin/sh")
            .args(["-c", "sleep 0.05; exit 0"])
            .spawn()
            .expect("spawn sibling");
        let sibling_pid = orphan_sibling.id() as libc::pid_t;

        let mut managed = Command::new("/bin/sh");
        managed.args(["-c", "sleep 0.25; exit 0"]);

        let outcome = run_supervised(&mut managed).expect("supervised run");
        assert_eq!(outcome.exit_code, 0);

        // Confirm sibling_pid was already reaped (waitpid returns -1 / ECHILD).
        let mut status: libc::c_int = 0;
        let rc = unsafe { libc::waitpid(sibling_pid, &mut status, libc::WNOHANG) };
        assert_eq!(rc, -1, "sibling child should already have been reaped");
        assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ECHILD));

        drop(orphan_sibling);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn reaps_orphaned_grandchild_as_subreaper() {
        let _lock = SUPERVISOR_TEST_LOCK.lock().unwrap();

        // Enable Linux subreaper mode so orphaned grandchildren reparent to this process,
        // exercising true PID 1 zombie-reaping semantics.
        let rc = unsafe { libc::prctl(libc::PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) };
        assert_eq!(rc, 0, "PR_SET_CHILD_SUBREAPER failed");

        let mut managed = Command::new("/bin/sh");
        // Spawn a grandchild in a subshell whose immediate parent exits right away,
        // reparenting the grandchild to us. Then managed waits and checks that
        // the grandchild is no longer a zombie (reaped by run_supervised).
        managed.args([
            "-c",
            "sh -c 'sleep 0.05 &' ; sleep 0.30 ; exit 0",
        ]);

        let outcome = run_supervised(&mut managed).expect("supervised subreaper run");
        assert_eq!(outcome.exit_code, 0);

        // No unreaped children should remain.
        let mut status: libc::c_int = 0;
        let rc = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
        assert_eq!(rc, -1);
        assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ECHILD));
    }
}
