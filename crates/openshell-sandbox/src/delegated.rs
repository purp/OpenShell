// SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

//! Process and access-plane assembly for the capability-free sandbox boundary.

use crate::native_api::{BoundaryExec, BoundaryLoopbackConnector};

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::time::Duration;

#[cfg(target_os = "linux")]
use miette::WrapErr as _;
use miette::{IntoDiagnostic as _, Result};
use openshell_core::policy::SandboxPolicy;
use openshell_core::provider_credentials::ProviderCredentialState;
use openshell_ocsf::{
    ActionId, ActivityId, DispositionId, LaunchTypeId, Process as OcsfProcess,
    ProcessActivityBuilder, SeverityId, StatusId, ocsf_emit,
};

use crate::process::{ProcessHandle, ProcessStatus, ResolvedWorkspace};

fn ocsf_ctx() -> openshell_ocsf::ContextRef<'static> {
    openshell_ocsf::ctx::ctx()
}

/// Spawn the admitted workload without placing the gateway or policy authority
/// inside its boundary.
#[allow(clippy::too_many_arguments, clippy::implicit_hasher)]
pub async fn spawn_workload(
    launcher: &crate::linux::workload_launcher::WorkloadLauncher,
    program: &str,
    args: &[String],
    workdir: Option<&str>,
    timeout_secs: u64,
    interactive: bool,
    policy: &SandboxPolicy,
    entrypoint_pid: Arc<AtomicU32>,
    provider_credentials: ProviderCredentialState,
    provider_env: std::collections::HashMap<String, String>,
    ca_file_paths: Option<(std::path::PathBuf, std::path::PathBuf)>,
    boundary_runtime: Option<Arc<crate::boundary_io::BoundaryRuntimeState>>,
    otlp_relay_active: bool,
) -> Result<SpawnedAgent> {
    // Driver-selected workspaces are the sandbox identity's home. This keeps
    // canonical and later exec processes consistent for image WorkingDir and
    // the managed /sandbox fallback without consulting privileged account
    // setup inside the capability-free boundary.
    let workspace = ResolvedWorkspace::new(workdir.map(str::to_string), true);

    #[cfg(target_os = "linux")]
    if let Some(workspace_root) = workspace.root()
        && workspace_root != openshell_core::driver_mounts::DEFAULT_WORKSPACE_ROOT
    {
        crate::process::validate_oci_workspace_as_effective_identity(std::path::Path::new(
            workspace_root,
        ))
        .wrap_err(openshell_core::driver_utils::WORKSPACE_VALIDATION_ERROR_CONTEXT)?;
    }

    #[cfg(target_os = "linux")]
    {
        let mode = if std::env::var_os("OPENSHELL_REQUIRE_RUNTIME_PID_LIMIT").is_some() {
            crate::process::RuntimePidLimitMode::Require
        } else {
            crate::process::RuntimePidLimitMode::Warn
        };
        crate::process::check_runtime_pid_limit(mode).wrap_err("check runtime PID limit")?;
    }

    let boundary_runtime = boundary_runtime
        .unwrap_or_else(crate::boundary_io::BoundaryRuntimeState::new_exclusive_pid_namespace);
    let mut user_environment = crate::process::configured_user_environment();
    user_environment.retain(|key, _value| !crate::process::is_proxy_env_var(key));
    let loopback_connector: Arc<dyn BoundaryLoopbackConnector> = Arc::new(
        crate::boundary_io::LocalLoopbackConnector::new(Some(boundary_runtime.clone())),
    );
    let boundary_exec: Arc<dyn BoundaryExec> =
        Arc::new(crate::boundary_exec::LocalBoundaryExec::new(
            policy.clone(),
            workspace.owned_root(),
            ca_file_paths.clone().map(Arc::new),
            provider_credentials,
            user_environment,
            boundary_runtime.clone(),
            otlp_relay_active,
            launcher.clone(),
        ));

    // Scheduler mode (brokered-openshell prototype): this process's standard
    // input is the Slurm task's. One look at it that does not wait, before
    // the workload starts. If it cannot be read even now, the workload gets
    // a stdin of its own that cannot be read either: a reader finds the
    // error itself, as under plain Slurm, and a workload that never reads
    // is left alone.
    let scheduler_mode = crate::launch_fd::scheduler_mode();
    let launcher_stdin = if scheduler_mode {
        crate::main_session::LauncherStdin::look()
    } else {
        crate::main_session::LauncherStdin::default()
    };
    let unreadable = launcher_stdin.unreadable().filter(|_| !interactive);
    let unreadable_stdin = unreadable.and_then(|error| match make_unreadable_stdin() {
        Ok(stdin) => {
            tracing::error!(
                kind = ?error.kind(),
                %error,
                "Task stdin relay: the launcher's standard input cannot be read; \
                 the workload is given a standard input that cannot be read"
            );
            Some(stdin)
        }
        Err(failure) => {
            // The relay finds the same error and fails the workload.
            tracing::warn!(%failure, "Task stdin relay: no unreadable standard input was made");
            None
        }
    });
    let given_unreadable = unreadable_stdin.is_some();

    // The delegated workload runs behind OpenShell's mediated network path,
    // so the generated trust files remain authoritative for its TLS settings.
    let tls_environment_mode = crate::child_env::TlsEnvironmentMode::Override;
    #[cfg(target_os = "linux")]
    let mut handle = ProcessHandle::spawn(
        launcher,
        program,
        args,
        &workspace,
        interactive,
        policy,
        ca_file_paths.as_ref(),
        tls_environment_mode,
        &provider_env,
        otlp_relay_active,
        unreadable_stdin,
    )
    .wrap_err("spawn delegated workload process")?;
    #[cfg(not(target_os = "linux"))]
    let mut handle = ProcessHandle::spawn(
        program,
        args,
        &workspace,
        interactive,
        policy,
        ca_file_paths.as_ref(),
        tls_environment_mode,
        &provider_env,
        otlp_relay_active,
    )?;

    entrypoint_pid.store(handle.pid(), Ordering::Release);
    let main_session = crate::main_session::MainSession::new(
        handle.take_io(),
        handle.pid(),
        Some(crate::container_log::ContainerLog::process_agent_output()),
    );
    let (terminal, signal_lock) = handle.signaling_state();
    // Scheduler mode: relay this process's standard input to the workload,
    // as the container log above relays the workload's output to this
    // process's stdout and stderr; other launches leave stdin to an attached
    // client. A relay that cannot deliver the whole input fails the
    // workload. A workload that was given an unreadable stdin has no relay.
    let stdin_relay = if given_unreadable {
        main_session.close_unrelayed_input();
        tokio::sync::watch::channel(crate::main_session::LauncherInput::Quiet).1
    } else {
        main_session.relay_launcher_input(
            scheduler_mode,
            launcher_stdin,
            fail_for_incomplete_stdin(AgentSignaler {
                pid: handle.pid(),
                terminal: terminal.clone(),
                signal_lock: signal_lock.clone(),
            }),
        )
    };
    boundary_runtime
        .register_process_group(handle.pid(), terminal.clone(), signal_lock.clone())
        .map_err(|error| miette::miette!(error.to_string()))?;

    ocsf_emit!(
        ProcessActivityBuilder::new(ocsf_ctx())
            .activity(ActivityId::Open)
            .action(ActionId::Allowed)
            .disposition(DispositionId::Allowed)
            .severity(SeverityId::Informational)
            .status(StatusId::Success)
            .launch_type(LaunchTypeId::Spawn)
            .process(OcsfProcess::new(program, i64::from(handle.pid())))
            .actor_process(crate::process::ocsf_launcher_process())
            .message(format!("Process started: pid={}", handle.pid()))
            .build()
    );

    Ok(SpawnedAgent {
        handle,
        timeout_secs,
        terminal,
        signal_lock,
        main_session,
        boundary_exec,
        loopback_connector,
        boundary_runtime,
        stdin_relay,
    })
}

/// A stdin for a workload whose launcher's stdin could not be read from the
/// start, and the session's end of it: the write end of a pipe that nobody
/// reads. A read of it fails (EBADF), as a read of the launcher's did, it is
/// a pipe as a workload's stdin always is, and it hands the workload
/// nothing else: a directory would be a directory to list.
fn make_unreadable_stdin() -> std::io::Result<(std::process::Stdio, tokio::process::ChildStdin)> {
    #[cfg(test)]
    if tests::NO_UNREADABLE_STDIN.load(Ordering::Relaxed) {
        return Err(std::io::Error::other("fixture: no pipe"));
    }
    let (reader, writer) = std::io::pipe()?;
    drop(reader);
    let session = std::process::ChildStdin::from(std::os::fd::OwnedFd::from(writer.try_clone()?));
    let session = tokio::process::ChildStdin::from_std(session)?;
    Ok((writer.into(), session))
}

/// How long a workload whose stdin relay failed may go on after SIGTERM
/// before SIGKILL: 30 s, Slurm's default `KillWait`, which is what a task
/// has between the scheduler's own SIGTERM and SIGKILL. An atomic only so
/// that a test's own child process can shorten it.
static STDIN_FAILURE_KILL_GRACE_MILLIS: AtomicU64 = AtomicU64::new(30_000);

/// How long [`SpawnedAgent::wait`] waits for the stdin relay's word on a
/// read in progress before it publishes a success. The relay starts a read
/// of this process's stdin only once that is readable, so a read in
/// progress is about to return, and a silent stdin costs an exit nothing.
const STDIN_VERDICT_BOUND: Duration = Duration::from_secs(5);

/// What the stdin relay calls when the workload's input is incomplete
/// (scheduler mode). The workload's stdin is a pipe, which could only end,
/// and the workload must not take what had arrived for its whole input.
/// The relay has recorded its failure by now, so [`SpawnedAgent::wait`]
/// publishes no success. The workload's group gets SIGTERM, the first step
/// of an expired timeout, and SIGKILL if the workload is still running
/// after the grace.
fn fail_for_incomplete_stdin(signaler: AgentSignaler) -> impl FnOnce() + Clone + Send + 'static {
    let runtime = tokio::runtime::Handle::current();
    move || {
        if let Err(error) = signaler.term() {
            tracing::warn!(%error, "Task stdin relay: the workload was not signalled");
        }
        let grace = Duration::from_millis(STDIN_FAILURE_KILL_GRACE_MILLIS.load(Ordering::Relaxed));
        runtime.spawn(async move {
            tokio::time::sleep(grace).await;
            // Refused once the workload has been reaped.
            if signaler.kill().is_ok() {
                tracing::error!(
                    ?grace,
                    "Task stdin relay: the workload was still running after SIGTERM and was killed"
                );
            }
        });
    }
}

/// Owned workload process and its live boundary capabilities.
pub struct SpawnedAgent {
    handle: ProcessHandle,
    timeout_secs: u64,
    terminal: Arc<AtomicBool>,
    signal_lock: Arc<std::sync::Mutex<()>>,
    main_session: Arc<crate::main_session::MainSession>,
    boundary_exec: Arc<dyn BoundaryExec>,
    loopback_connector: Arc<dyn BoundaryLoopbackConnector>,
    boundary_runtime: Arc<crate::boundary_io::BoundaryRuntimeState>,
    /// Where the stdin relay stands: whether it could not deliver the
    /// workload's whole input.
    stdin_relay: tokio::sync::watch::Receiver<crate::main_session::LauncherInput>,
}

impl SpawnedAgent {
    #[must_use]
    pub fn signaler(&self) -> AgentSignaler {
        AgentSignaler {
            pid: self.handle.pid(),
            terminal: self.terminal.clone(),
            signal_lock: self.signal_lock.clone(),
        }
    }

    #[must_use]
    pub fn boundary_exec(&self) -> Arc<dyn BoundaryExec> {
        self.boundary_exec.clone()
    }

    #[must_use]
    pub fn loopback_connector(&self) -> Arc<dyn BoundaryLoopbackConnector> {
        self.loopback_connector.clone()
    }

    /// Retained canonical-process I/O owned by the boundary.
    #[must_use]
    pub fn main_session(&self) -> Arc<crate::main_session::MainSession> {
        self.main_session.clone()
    }

    /// Wait for the canonical process to exit, enforcing its admitted
    /// wall-clock timeout. Completion does not end the boundary: exec and
    /// loopback forwarding remain available until the boundary owner tears
    /// down the retained runtime.
    pub async fn wait(&mut self) -> Result<ProcessStatus> {
        let signaler = self.signaler();
        let status = if self.timeout_secs == 0 {
            self.handle.wait().await.into_diagnostic()?
        } else if let Ok(status) =
            tokio::time::timeout(Duration::from_secs(self.timeout_secs), self.handle.wait()).await
        {
            status.into_diagnostic()?
        } else {
            let _ = signaler.term();
            tokio::time::sleep(Duration::from_millis(100)).await;
            let _ = signaler.kill();
            self.handle.wait().await.into_diagnostic()?
        };
        // After an incomplete stdin the workload's own success is not
        // published: the workload ends as the SIGTERM it was sent would
        // have ended it, so the scheduler records a failed task. Its own
        // failure, or the signal that killed it, is published as it is.
        // The relay's word on a read in progress is waited for: a read
        // error that came before the exit is not missed.
        let status = if status.success()
            && crate::main_session::launcher_input_failed(
                &mut self.stdin_relay,
                STDIN_VERDICT_BOUND,
            )
            .await
        {
            use std::os::unix::process::ExitStatusExt as _;
            ProcessStatus::from(std::process::ExitStatus::from_raw(libc::SIGTERM))
        } else {
            status
        };
        self.boundary_runtime
            .unregister_process_group(self.handle.pid(), &self.terminal);
        let _ = self.main_session.finish(status.code(), false).await;
        self.main_session.mark_terminal_reported();
        Ok(status)
    }
}

/// Lock-free process-group signal handle used while another task owns `wait`.
#[derive(Clone)]
pub struct AgentSignaler {
    pid: u32,
    terminal: Arc<AtomicBool>,
    signal_lock: Arc<std::sync::Mutex<()>>,
}

#[cfg(unix)]
impl AgentSignaler {
    /// Process ID of the agent's process group leader.
    #[cfg(test)]
    pub(crate) fn pid(&self) -> u32 {
        self.pid
    }

    fn deliver(&self, signal: nix::sys::signal::Signal) -> Result<()> {
        let _guard = self
            .signal_lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if self.terminal.load(Ordering::Acquire) {
            return Err(miette::miette!("agent has exited"));
        }
        let pid = i32::try_from(self.pid).unwrap_or(i32::MAX);
        nix::sys::signal::killpg(nix::unistd::Pid::from_raw(pid), signal).into_diagnostic()
    }

    pub fn term(&self) -> Result<()> {
        self.deliver(nix::sys::signal::Signal::SIGTERM)
    }

    pub fn kill(&self) -> Result<()> {
        self.deliver(nix::sys::signal::Signal::SIGKILL)
    }

    pub fn interrupt(&self) -> Result<()> {
        self.deliver(nix::sys::signal::Signal::SIGINT)
    }

    pub fn hangup(&self) -> Result<()> {
        self.deliver(nix::sys::signal::Signal::SIGHUP)
    }

    /// Deliver `signal` to the agent's own process only, not its group, as
    /// Slurm signals a task by default (brokered-openshell prototype,
    /// scheduler signal mode). Guarded like [`Self::deliver`], so a reaped
    /// PID is never signalled.
    pub fn deliver_to_process(&self, signal: nix::sys::signal::Signal) -> Result<()> {
        let _guard = self
            .signal_lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if self.terminal.load(Ordering::Acquire) {
            return Err(miette::miette!("agent has exited"));
        }
        let pid = i32::try_from(self.pid).unwrap_or(i32::MAX);
        nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), signal).into_diagnostic()
    }
}

/// The hand-over of this process's standard input in [`spawn_workload`].
/// Scheduler mode, the grace and descriptor 0 belong to the whole process, so
/// each test runs its body in a child process of its own: the test executable
/// again, with the marker set and the standard input the case needs.
#[cfg(test)]
mod tests {
    use std::io::{BufRead as _, BufReader, Read as _, Write as _};
    use std::os::fd::OwnedFd;
    use std::process::{Child, Command, Stdio};

    use super::*;
    use crate::main_session::MainOutput;

    const CHILD_MARKER: &str = "OPENSHELL_TEST_TASK_STDIN_CHILD";

    /// For a test's own child process: no unreadable stdin can be made.
    pub(super) static NO_UNREADABLE_STDIN: AtomicBool = AtomicBool::new(false);

    fn in_child() -> bool {
        std::env::var_os(CHILD_MARKER).is_some()
    }

    /// Start test `name` again in a child process whose standard input is
    /// `stdin`.
    fn rerun(name: &str, stdin: Stdio) -> Child {
        Command::new(std::env::current_exe().expect("current test executable"))
            .args([
                "--exact",
                &format!("delegated::tests::{name}"),
                "--nocapture",
            ])
            .env(CHILD_MARKER, "1")
            .stdin(stdin)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("run the test in a child process")
    }

    fn finished(child: Child) -> (bool, String) {
        let output = child.wait_with_output().expect("wait for the child test");
        let text = format!(
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        (output.status.success(), text)
    }

    /// Run test `name` in a child whose standard input holds two lines from
    /// its start, so also at the first look, and then ends. The child test
    /// must pass.
    fn rerun_with_two_lines(name: &str) {
        let (reader, mut writer) = std::io::pipe().expect("a pipe");
        writer.write_all(b"line1\nline2\n").expect("fill the pipe");
        drop(writer);
        let (passed, text) = finished(rerun(name, Stdio::from(reader)));
        assert!(passed, "the child test failed:\n{text}");
    }

    /// Read the child's stdout until its workload has printed `ready`.
    fn until_ready(child: &mut Child) -> (BufReader<std::process::ChildStdout>, String) {
        let mut stdout = BufReader::new(child.stdout.take().expect("the child's stdout"));
        let mut text = String::new();
        while !text.contains("ready") {
            let read = stdout.read_line(&mut text).expect("the child's stdout");
            assert_ne!(read, 0, "the child ended before `ready`:\n{text}");
        }
        (stdout, text)
    }

    /// In the child: start `sh -c SCRIPT` through [`spawn_workload`], and
    /// return what it wrote and how it ended.
    fn run(script: &str) -> (Vec<u8>, ProcessStatus) {
        // A child that hangs before its workload has started fails its test.
        std::thread::spawn(|| {
            std::thread::sleep(Duration::from_secs(40));
            std::process::abort();
        });
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("test runtime");
        let (launcher, listener) =
            crate::linux::workload_launcher::start().expect("start the workload launcher");
        let _broker = crate::network_broker::NetworkBroker::start_for_test(listener)
            .expect("start the network broker");
        let policy = SandboxPolicy {
            version: 1,
            filesystem: openshell_core::policy::FilesystemPolicy::default(),
            network: openshell_core::policy::NetworkPolicy {
                mode: openshell_core::policy::NetworkMode::Proxy,
                proxy: Some(openshell_core::policy::ProxyPolicy {
                    http_addr: Some("127.0.0.1:3128".parse().expect("proxy address")),
                }),
            },
            landlock: openshell_core::policy::LandlockPolicy::default(),
            process: openshell_core::policy::ProcessPolicy::default(),
        };
        runtime.block_on(async {
            let mut spawned = spawn_workload(
                &launcher,
                "/bin/sh",
                &["-c".to_string(), script.to_string()],
                None,
                0,
                false,
                &policy,
                Arc::new(AtomicU32::new(0)),
                ProviderCredentialState::from_child_env_snapshot(
                    0,
                    std::collections::HashMap::new(),
                ),
                std::collections::HashMap::new(),
                None,
                None,
                false,
            )
            .await
            .expect("spawn the workload");
            let mut output = spawned.main_session().subscribe();
            let status = tokio::time::timeout(Duration::from_secs(20), spawned.wait())
                .await
                .expect("the workload did not end")
                .expect("wait for the workload");
            let mut stdout = Vec::new();
            loop {
                match output.recv().await {
                    Ok(MainOutput::Stdout(data)) => stdout.extend_from_slice(&data),
                    Ok(MainOutput::Stderr(_)) | Err(_) => {}
                    Ok(MainOutput::Exit(_)) => break,
                }
            }
            (stdout, status)
        })
    }

    /// In scheduler mode what arrives on this process's standard input
    /// reaches the workload, and its end closes the workload's stdin: `cat`
    /// copies the two lines and exits 0.
    #[test]
    fn scheduler_mode_hands_this_process_stdin_to_the_workload() {
        if in_child() {
            crate::launch_fd::enter_scheduler_mode_for_test();
            let (stdout, status) = run("exec cat");
            assert!(status.success(), "cat ended with {}", status.code());
            assert_eq!(stdout, b"line1\nline2\n");
            return;
        }
        rerun_with_two_lines("scheduler_mode_hands_this_process_stdin_to_the_workload");
    }

    /// Outside scheduler mode this process's standard input is not the
    /// workload's: nothing reads it, so its bytes are still there when the
    /// workload has ended.
    #[test]
    fn this_process_stdin_is_left_unread_outside_scheduler_mode() {
        if in_child() {
            let (stdout, status) = run("echo ran");
            assert!(status.success(), "sh ended with {}", status.code());
            assert_eq!(stdout, b"ran\n");
            let mut unread = Vec::new();
            std::io::stdin()
                .read_to_end(&mut unread)
                .expect("read this process's stdin");
            assert_eq!(
                unread, b"line1\nline2\n",
                "this process's stdin was read outside scheduler mode"
            );
            return;
        }
        rerun_with_two_lines("this_process_stdin_is_left_unread_outside_scheduler_mode");
    }

    /// A read of this process's standard input that fails for good, for test
    /// `name`. In the child, in scheduler mode and with a grace of 2 s in
    /// place of the default, which must be Slurm's default `KillWait`:
    /// `sh -c SCRIPT`, which must print `ready` first, and `ended` is given
    /// what it wrote and how it ended. In the parent: the child's standard
    /// input is a socket that carries three bytes and, once `ready` has
    /// arrived, is reset by its peer; returns what the child wrote.
    fn failed_read(
        name: &str,
        script: &str,
        ended: impl FnOnce(&[u8], ProcessStatus),
    ) -> Option<String> {
        if in_child() {
            // As the runtime does, write the log to this process's stderr.
            tracing_subscriber::fmt()
                .with_ansi(false)
                .with_writer(std::io::stderr)
                .init();
            crate::launch_fd::enter_scheduler_mode_for_test();
            let default = STDIN_FAILURE_KILL_GRACE_MILLIS.swap(2_000, Ordering::Relaxed);
            assert_eq!(default, 30_000, "the default grace before SIGKILL");
            let (stdout, status) = run(script);
            ended(&stdout, status);
            return None;
        }
        let (ours, theirs) = std::os::unix::net::UnixStream::pair().expect("a socket pair");
        // A socket closed with input it never read resets the connection:
        // its peer's read fails once the peer has read what was sent.
        (&theirs).write_all(b"x").expect("leave a byte unread");
        (&ours).write_all(b"abc").expect("send three bytes");
        let mut child = rerun(name, Stdio::from(OwnedFd::from(theirs)));
        let (mut stdout, mut text) = until_ready(&mut child);
        drop(ours);
        stdout
            .read_to_string(&mut text)
            .expect("read the child's stdout");
        let (passed, errors) = finished(child);
        assert!(passed, "the child test failed:\n{text}{errors}");
        Some(text + &errors)
    }

    /// The relay logs the failed read with its kind and the bytes it had
    /// relayed, and the workload is ended by SIGTERM rather than by an end of
    /// input.
    #[test]
    fn a_failed_read_of_this_process_stdin_is_logged_and_ends_the_workload() {
        let text = failed_read(
            "a_failed_read_of_this_process_stdin_is_logged_and_ends_the_workload",
            "echo ready; exec cat",
            |_stdout, status| {
                assert_eq!(
                    status.signal(),
                    Some(libc::SIGTERM),
                    "cat ended with {}",
                    status.code()
                );
            },
        );
        let Some(text) = text else { return };
        assert!(
            text.contains("Task stdin relay: reading the launcher's standard input failed")
                && text.contains("kind=ConnectionReset")
                && text.contains("relayed_bytes=3"),
            "the failed read was not logged with its kind and the bytes relayed:\n{text}"
        );
    }

    /// A workload that ignores SIGTERM, takes the three bytes for its whole
    /// input and exits 0 is not published as a success: it ends as the
    /// SIGTERM would have ended it.
    #[test]
    fn a_workload_that_ignores_sigterm_does_not_succeed_after_a_failed_read() {
        failed_read(
            "a_workload_that_ignores_sigterm_does_not_succeed_after_a_failed_read",
            "trap '' TERM; echo ready; cat; echo went-on",
            |stdout, status| {
                assert_eq!(stdout, b"ready\nabcwent-on\n");
                assert_eq!(
                    status.signal(),
                    Some(libc::SIGTERM),
                    "the workload ended with {}",
                    status.code()
                );
            },
        );
    }

    /// A workload that ignores SIGTERM and goes on is killed after the grace.
    #[test]
    fn a_workload_that_ignores_sigterm_and_goes_on_is_killed_after_a_failed_read() {
        failed_read(
            "a_workload_that_ignores_sigterm_and_goes_on_is_killed_after_a_failed_read",
            "trap '' TERM; echo ready; cat; echo went-on; sleep 60",
            |stdout, status| {
                assert_eq!(stdout, b"ready\nabcwent-on\n");
                assert_eq!(
                    status.signal(),
                    Some(libc::SIGKILL),
                    "the workload ended with {}",
                    status.code()
                );
            },
        );
    }

    /// A read error that came before the workload's exit is not missed when
    /// the relay's thread is held up before it records it: the workload exits
    /// 0 a second after the read failed, the relay records the failure a
    /// second and a half later, and no success is published.
    #[test]
    fn a_read_error_before_the_workload_exits_is_not_missed() {
        if in_child() {
            crate::main_session::FAILED_READ_PAUSE_MILLIS.store(2_500, Ordering::Relaxed);
        }
        failed_read(
            "a_read_error_before_the_workload_exits_is_not_missed",
            "echo ready; sleep 1",
            |_stdout, status| {
                assert_eq!(
                    status.signal(),
                    Some(libc::SIGTERM),
                    "the workload ended with {}",
                    status.code()
                );
            },
        );
    }

    /// A standard input that cannot be read from the start, for test `name`:
    /// the write end of a pipe, whose read fails (EBADF). In the child, in
    /// scheduler mode: `sh -c SCRIPT`, and `ended` is given what it wrote and
    /// how it ended. In the parent: returns what the child wrote.
    fn unreadable_from_the_start(
        name: &str,
        script: &str,
        ended: impl FnOnce(&[u8], ProcessStatus),
    ) -> Option<String> {
        if in_child() {
            tracing_subscriber::fmt()
                .with_ansi(false)
                .with_writer(std::io::stderr)
                .init();
            crate::launch_fd::enter_scheduler_mode_for_test();
            let (stdout, status) = run(script);
            ended(&stdout, status);
            return None;
        }
        let (_reader, writer) = std::io::pipe().expect("a pipe");
        let (passed, text) = finished(rerun(name, Stdio::from(writer)));
        assert!(passed, "the child test failed:\n{text}");
        Some(text)
    }

    /// The workload is given a stdin that cannot be read either. A reader
    /// finds the error itself and goes on: `cat` fails, the script ends 0,
    /// and nothing is signalled. The runtime says what it did.
    #[test]
    fn a_reader_finds_a_stdin_that_cannot_be_read_from_the_start_itself() {
        let text = unreadable_from_the_start(
            "a_reader_finds_a_stdin_that_cannot_be_read_from_the_start_itself",
            "cat; echo \"cat=$?\"",
            |stdout, status| {
                assert!(status.success(), "sh ended with {}", status.code());
                assert_eq!(stdout, b"cat=1\n");
            },
        );
        let Some(text) = text else { return };
        assert!(
            text.contains("the workload is given a standard input that cannot be read")
                && text.contains("Bad file descriptor")
                && !text.contains("the workload is ended"),
            "the unreadable stdin was not handed on, or not logged:\n{text}"
        );
    }

    /// A workload that never reads such a stdin is left alone.
    #[test]
    fn a_workload_that_never_reads_a_stdin_that_cannot_be_read_is_left_alone() {
        unreadable_from_the_start(
            "a_workload_that_never_reads_a_stdin_that_cannot_be_read_is_left_alone",
            "sleep 1; echo done",
            |stdout, status| {
                assert!(status.success(), "sh ended with {}", status.code());
                assert_eq!(stdout, b"done\n");
            },
        );
    }

    /// When no unreadable stdin can be made for the workload, the read error
    /// is the relay's to find: a failed read like any other, not an end of
    /// input.
    #[test]
    fn a_stdin_that_cannot_be_read_fails_the_workload_when_none_can_be_made() {
        if in_child() {
            NO_UNREADABLE_STDIN.store(true, Ordering::Relaxed);
        }
        unreadable_from_the_start(
            "a_stdin_that_cannot_be_read_fails_the_workload_when_none_can_be_made",
            "exec cat",
            |_stdout, status| {
                assert_eq!(
                    status.signal(),
                    Some(libc::SIGTERM),
                    "cat ended with {}",
                    status.code()
                );
            },
        );
    }

    /// An end of input at the first look closes the workload's stdin.
    #[test]
    fn an_end_of_input_at_the_first_look_closes_the_workloads_stdin() {
        if in_child() {
            crate::launch_fd::enter_scheduler_mode_for_test();
            let (stdout, status) = run("cat; echo after-eof");
            assert!(status.success(), "sh ended with {}", status.code());
            assert_eq!(stdout, b"after-eof\n");
            return;
        }
        let child = rerun(
            "an_end_of_input_at_the_first_look_closes_the_workloads_stdin",
            Stdio::null(),
        );
        let (passed, text) = finished(child);
        assert!(passed, "the child test failed:\n{text}");
    }

    /// A stdin with nothing to read at the first look goes to the relay: what
    /// arrives once the workload runs reaches it, and so does its end.
    #[test]
    fn input_that_arrives_after_the_first_look_is_relayed() {
        if in_child() {
            crate::launch_fd::enter_scheduler_mode_for_test();
            let (stdout, status) = run("echo ready; cat");
            assert!(status.success(), "sh ended with {}", status.code());
            assert_eq!(stdout, b"ready\nlate\n");
            return;
        }
        let mut child = rerun(
            "input_that_arrives_after_the_first_look_is_relayed",
            Stdio::piped(),
        );
        let mut late = child.stdin.take().expect("the child's stdin");
        let (mut stdout, mut text) = until_ready(&mut child);
        late.write_all(b"late\n").expect("write the child's stdin");
        drop(late);
        stdout
            .read_to_string(&mut text)
            .expect("read the child's stdout");
        let (passed, errors) = finished(child);
        assert!(passed, "the child test failed:\n{text}{errors}");
    }

    /// Whether this process has the relay's thread.
    fn relay_thread_lives() -> bool {
        std::fs::read_dir("/proc/self/task")
            .expect("this process's threads")
            .flatten()
            .any(|task| {
                std::fs::read_to_string(task.path().join("comm"))
                    .is_ok_and(|name| name.trim_end() == "task-stdin")
            })
    }

    /// A stdin that stays open and silent does not hold back the workload's
    /// exit, and the relay ends once the workload has.
    #[test]
    fn a_silent_stdin_neither_delays_the_exit_nor_keeps_the_relay() {
        if in_child() {
            crate::launch_fd::enter_scheduler_mode_for_test();
            let began = std::time::Instant::now();
            let (_stdout, status) = run("exit 0");
            assert!(status.success(), "sh ended with {}", status.code());
            assert!(
                began.elapsed() < Duration::from_secs(3),
                "the exit waited for a read of a silent stdin"
            );
            while relay_thread_lives() {
                assert!(
                    began.elapsed() < Duration::from_secs(8),
                    "the relay outlived the workload"
                );
                std::thread::sleep(Duration::from_millis(50));
            }
            return;
        }
        let mut child = rerun(
            "a_silent_stdin_neither_delays_the_exit_nor_keeps_the_relay",
            Stdio::piped(),
        );
        // Held, so that the child's stdin stays open and silent.
        let silent = child.stdin.take();
        let (passed, text) = finished(child);
        drop(silent);
        assert!(passed, "the child test failed:\n{text}");
    }

    /// A workload that has been reaped is not signalled, at once or after the
    /// grace: by then its process group's number may be another's. Here that
    /// number is a bystander's.
    #[tokio::test]
    async fn a_reaped_workload_is_not_signalled_after_a_failed_read() {
        use std::os::unix::process::CommandExt as _;

        let mut bystander = Command::new("sleep")
            .arg("30")
            .process_group(0)
            .spawn()
            .expect("a bystander in a process group of its own");
        STDIN_FAILURE_KILL_GRACE_MILLIS.store(100, Ordering::Relaxed);
        let reaped = AgentSignaler {
            pid: bystander.id(),
            terminal: Arc::new(AtomicBool::new(true)),
            signal_lock: Arc::default(),
        };

        fail_for_incomplete_stdin(reaped)();
        tokio::time::sleep(Duration::from_millis(500)).await;

        let ended = bystander.try_wait().expect("look at the bystander");
        bystander.kill().expect("end the bystander");
        bystander.wait().expect("reap the bystander");
        assert!(ended.is_none(), "a reaped workload's group was signalled");
    }

    /// A workload that handles SIGTERM within the grace and fails by itself
    /// keeps its own exit code.
    #[test]
    fn a_workload_that_fails_by_itself_after_a_failed_read_keeps_its_exit_code() {
        failed_read(
            "a_workload_that_fails_by_itself_after_a_failed_read_keeps_its_exit_code",
            "trap 'exit 3' TERM; echo ready; cat; sleep 20",
            |_stdout, status| {
                assert_eq!(
                    status.exit_code(),
                    Some(3),
                    "the workload ended with {}",
                    status.code()
                );
            },
        );
    }
}
