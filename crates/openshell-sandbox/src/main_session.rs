// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

//! Retained I/O multiplexer for the canonical sandbox process.

use crate::native_api::{BoundaryProcess, BoundaryTerminal, ProcessAttachment};

use std::collections::VecDeque;
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use bytes::Bytes;
use nix::fcntl::{FcntlArg, OFlag, fcntl};
use rustix::termios::Winsize;
use tokio::io::unix::AsyncFd;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::Notify;
use tokio::sync::watch;

use openshell_isolation_interface::contract::BoundarySignal;

use crate::container_log::{AgentOutputSink, AgentStream};
use crate::process::ProcessIo;

const OUTPUT_BUFFER_BYTES: usize = 1024 * 1024;

#[derive(Clone, Debug)]
pub enum MainOutput {
    Stdout(Bytes),
    Stderr(Bytes),
    Exit(i32),
}

impl MainOutput {
    fn len(&self) -> usize {
        match self {
            Self::Stdout(data) | Self::Stderr(data) => data.len(),
            Self::Exit(_) => 0,
        }
    }
}

#[derive(Clone, Debug)]
struct SequencedOutput {
    sequence: u64,
    event: MainOutput,
}

#[derive(Debug)]
struct OutputLogState {
    events: VecDeque<SequencedOutput>,
    retained_bytes: usize,
    next_sequence: u64,
    consumed_through: u64,
}

#[derive(Debug)]
struct OutputLog {
    state: Mutex<OutputLogState>,
    version: watch::Sender<u64>,
    /// Exec output must not discard bytes while its consumer is slow.
    lossless: bool,
    space_version: watch::Sender<u64>,
    failed: AtomicBool,
    post_exit: AtomicBool,
    subscribers: AtomicUsize,
    terminal_reported: AtomicBool,
    terminal_reported_notify: Notify,
}

impl OutputLog {
    fn new() -> Arc<Self> {
        Self::with_lossless(false)
    }

    fn with_lossless(lossless: bool) -> Arc<Self> {
        let (version, _) = watch::channel(0);
        let (space_version, _) = watch::channel(0);
        Arc::new(Self {
            state: Mutex::new(OutputLogState {
                events: VecDeque::new(),
                retained_bytes: 0,
                next_sequence: 0,
                consumed_through: 0,
            }),
            version,
            lossless,
            space_version,
            failed: AtomicBool::new(false),
            post_exit: AtomicBool::new(false),
            subscribers: AtomicUsize::new(0),
            terminal_reported: AtomicBool::new(false),
            terminal_reported_notify: Notify::new(),
        })
    }

    fn publish(&self, event: MainOutput) {
        let version = {
            let mut state = self.state.lock().expect("main output log lock poisoned");
            let sequence = state.next_sequence;
            state.next_sequence = state
                .next_sequence
                .checked_add(1)
                .expect("main output sequence exhausted");
            state.retained_bytes += event.len();
            state.events.push_back(SequencedOutput { sequence, event });
            while state.retained_bytes > OUTPUT_BUFFER_BYTES {
                let Some(removed) = state.events.pop_front() else {
                    break;
                };
                state.retained_bytes = state.retained_bytes.saturating_sub(removed.event.len());
            }
            state.next_sequence
        };
        self.version.send_replace(version);
    }

    /// Bound memory by making the process reader wait for the attachment.
    /// A stalled or absent attachment eventually fails the exec rather than
    /// allowing a successful result with missing output.
    async fn publish_lossless(&self, event: MainOutput) -> bool {
        self.publish_lossless_with_timeout(event, Self::STALL_TIMEOUT)
            .await
    }

    const STALL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);

    fn fail(&self) {
        self.failed.store(true, Ordering::Release);
        self.space_version.send_modify(|version| *version += 1);
    }

    fn stop_retaining_after_exit(&self) {
        let state = self.state.lock().expect("main output log lock poisoned");
        let changed = !self.post_exit.swap(true, Ordering::AcqRel);
        drop(state);
        if changed {
            self.space_version.send_modify(|version| *version += 1);
        }
    }

    async fn publish_lossless_with_timeout(
        &self,
        event: MainOutput,
        stall_timeout: std::time::Duration,
    ) -> bool {
        // A descendant may keep the inherited pipe open after its parent
        // exits. Drain that pipe without retaining unbounded post-exit output.
        if self.post_exit.load(Ordering::Acquire) {
            return true;
        }
        let mut space = self.space_version.subscribe();
        loop {
            let _ = space.borrow_and_update();
            if self.failed.load(Ordering::Acquire) {
                return false;
            }
            let published = {
                let mut state = self.state.lock().expect("main output log lock poisoned");
                while state.retained_bytes + event.len() > OUTPUT_BUFFER_BYTES
                    && state
                        .events
                        .front()
                        .is_some_and(|front| front.sequence < state.consumed_through)
                {
                    let removed = state.events.pop_front().expect("front was checked");
                    state.retained_bytes -= removed.event.len();
                }
                if state.retained_bytes + event.len() > OUTPUT_BUFFER_BYTES {
                    None
                } else {
                    let sequence = state.next_sequence;
                    state.next_sequence = state
                        .next_sequence
                        .checked_add(1)
                        .expect("main output sequence exhausted");
                    state.retained_bytes += event.len();
                    state.events.push_back(SequencedOutput {
                        sequence,
                        event: event.clone(),
                    });
                    Some(state.next_sequence)
                }
            };
            if let Some(version) = published {
                self.version.send_replace(version);
                return true;
            }
            let timed_out = if self.subscribers.load(Ordering::Acquire) == 0 {
                tokio::time::timeout(stall_timeout, space.changed())
                    .await
                    .is_err()
            } else {
                let _ = space.changed().await;
                false
            };
            if timed_out && self.subscribers.load(Ordering::Acquire) == 0 {
                self.fail();
                return false;
            }
        }
    }

    fn subscribe(self: &Arc<Self>) -> MainOutputCursor {
        let version = self.version.subscribe();
        let mut state = self.state.lock().expect("main output log lock poisoned");
        let next_sequence = state
            .events
            .front()
            .map_or(state.next_sequence, |retained| retained.sequence);
        if self.lossless {
            state.consumed_through = next_sequence;
            self.subscribers.fetch_add(1, Ordering::AcqRel);
        }
        drop(state);
        if self.lossless {
            self.space_version.send_modify(|version| *version += 1);
        }
        MainOutputCursor {
            output: Arc::clone(self),
            next_sequence,
            version,
        }
    }
}

#[derive(Debug)]
struct TerminalAttachmentState {
    active: usize,
    process_finished: bool,
    expectation: AttachmentExpectation,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum AttachmentExpectation {
    None,
    Pending,
    Satisfied,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct MainOutputLagged {
    pub skipped: u64,
}

pub struct MainOutputCursor {
    output: Arc<OutputLog>,
    next_sequence: u64,
    version: watch::Receiver<u64>,
}

impl Drop for MainOutputCursor {
    fn drop(&mut self) {
        if self.output.lossless {
            self.output.subscribers.fetch_sub(1, Ordering::AcqRel);
            self.output
                .space_version
                .send_modify(|version| *version += 1);
        }
    }
}

impl MainOutputCursor {
    pub async fn recv(&mut self) -> Result<MainOutput, MainOutputLagged> {
        loop {
            if self.output.lossless && self.output.failed.load(Ordering::Acquire) {
                return Err(MainOutputLagged { skipped: 0 });
            }
            let next = {
                let mut state = self
                    .output
                    .state
                    .lock()
                    .expect("main output log lock poisoned");
                let oldest = state
                    .events
                    .front()
                    .map_or(state.next_sequence, |event| event.sequence);
                if self.next_sequence < oldest {
                    let skipped = oldest - self.next_sequence;
                    self.next_sequence = oldest;
                    return Err(MainOutputLagged { skipped });
                }
                if self.next_sequence >= state.next_sequence {
                    None
                } else {
                    let offset = usize::try_from(self.next_sequence - oldest)
                        .expect("main output cursor offset exceeds usize");
                    let event = state
                        .events
                        .get(offset)
                        .expect("main output cursor references retained event")
                        .event
                        .clone();
                    self.next_sequence += 1;
                    if self.output.lossless {
                        state.consumed_through = self.next_sequence;
                        self.output
                            .space_version
                            .send_modify(|version| *version += 1);
                    }
                    Some(event)
                }
            };
            if let Some(event) = next {
                return Ok(event);
            }
            // The log owns a sender for the cursor lifetime, so closure is not
            // expected. A changed version means there is another event to read.
            let _ = self.version.changed().await;
        }
    }
}

#[cfg_attr(test, derive(Debug, PartialEq, Eq))]
pub(crate) enum MainInput {
    Data(Vec<u8>),
    Close,
}

#[derive(Clone)]
pub(crate) struct MainInputSender {
    sender: tokio::sync::mpsc::Sender<MainInput>,
}

impl MainInputSender {
    #[cfg(test)]
    pub(crate) async fn send(&self, data: Vec<u8>) -> Result<(), &'static str> {
        self.sender
            .send(MainInput::Data(data))
            .await
            .map_err(|_| "canonical process stdin closed")
    }

    /// Wait for room in the input queue. Delivering through the permit
    /// cannot block, so it can be admitted under a short guard after the
    /// wait.
    pub(crate) async fn reserve(&self) -> Result<MainInputPermit<'_>, &'static str> {
        self.sender
            .reserve()
            .await
            .map(MainInputPermit)
            .map_err(|_| "canonical process stdin closed")
    }
}

/// Room for one input in a main process's queue.
pub(crate) struct MainInputPermit<'a>(tokio::sync::mpsc::Permit<'a, MainInput>);

impl MainInputPermit<'_> {
    pub(crate) fn send(self, data: Vec<u8>) {
        self.0.send(MainInput::Data(data));
    }
}

pub struct MainSession {
    pid: u32,
    terminal: bool,
    input: MainInputSender,
    output: Arc<OutputLog>,
    input_owner: Mutex<Option<u64>>,
    input_closed: AtomicBool,
    next_owner: AtomicU64,
    pty_master: Option<Arc<std::fs::File>>,
    boundary_process: Option<Arc<dyn BoundaryProcess>>,
    boundary_terminal: Option<Arc<dyn BoundaryTerminal>>,
    readers_remaining: AtomicUsize,
    readers_done: Notify,
    finished: AtomicBool,
    terminal_attachments: Mutex<TerminalAttachmentState>,
    terminal_attachments_done: Notify,
    container_log: Option<AgentOutputSink>,
    container_log_released: watch::Sender<bool>,
}

impl MainSession {
    const REMOTE_OUTPUT_DRAIN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);
    const CONTAINER_LOG_DRAIN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(30);
    /// Scheduler signal mode (brokered-openshell prototype): how long the
    /// canonical process's output may still drain once it has exited before
    /// its exit is published. Slurm ends a step when its task exits and kills
    /// what is left, so a descendant holding the output open must not keep
    /// the task alive.
    const SCHEDULER_OUTPUT_DRAIN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);
    #[cfg(test)]
    pub fn inert() -> Arc<Self> {
        Self::inert_with_input().0
    }

    /// [`Self::inert`], and the queue its stdin is delivered to.
    #[cfg(test)]
    pub(crate) fn inert_with_input() -> (Arc<Self>, tokio::sync::mpsc::Receiver<MainInput>) {
        let (input, input_rx) = tokio::sync::mpsc::channel(64);
        let session = Arc::new(Self {
            pid: 1,
            terminal: false,
            input: MainInputSender { sender: input },
            output: OutputLog::new(),
            input_owner: Mutex::new(None),
            input_closed: AtomicBool::new(false),
            next_owner: AtomicU64::new(1),
            pty_master: None,
            boundary_process: None,
            boundary_terminal: None,
            readers_remaining: AtomicUsize::new(0),
            readers_done: Notify::new(),
            finished: AtomicBool::new(false),
            terminal_attachments: Mutex::new(TerminalAttachmentState {
                active: 0,
                process_finished: false,
                expectation: AttachmentExpectation::None,
            }),
            terminal_attachments_done: Notify::new(),
            container_log: None,
            container_log_released: watch::channel(false).0,
        });
        (session, input_rx)
    }

    #[cfg(test)]
    pub fn terminal_for_test() -> (Arc<Self>, std::fs::File) {
        let pty = nix::pty::openpty(None, None).expect("open test PTY");
        let slave = std::fs::File::from(pty.slave);
        (
            Self::new(ProcessIo::Pty(std::fs::File::from(pty.master)), 1, None),
            slave,
        )
    }

    #[cfg(test)]
    #[allow(unsafe_code)]
    pub fn terminal_size_for_test(&self) -> (u16, u16) {
        let master = self.pty_master.as_ref().expect("terminal PTY master");
        let winsize = rustix::termios::tcgetwinsize(master).expect("read terminal dimensions");
        (winsize.ws_col, winsize.ws_row)
    }

    #[must_use]
    pub fn new(io: ProcessIo, pid: u32, container_log: Option<AgentOutputSink>) -> Arc<Self> {
        let terminal = matches!(io, ProcessIo::Pty(_));
        let (input, input_rx) = tokio::sync::mpsc::channel(64);
        let pty_master = match &io {
            ProcessIo::Pty(master) => {
                set_nonblocking(master).expect("set canonical PTY master nonblocking");
                master.try_clone().ok().map(Arc::new)
            }
            ProcessIo::Pipes { .. } => None,
        };
        let session = Arc::new(Self {
            pid,
            terminal,
            input: MainInputSender { sender: input },
            output: OutputLog::new(),
            input_owner: Mutex::new(None),
            input_closed: AtomicBool::new(false),
            next_owner: AtomicU64::new(1),
            pty_master,
            boundary_process: None,
            boundary_terminal: None,
            readers_remaining: AtomicUsize::new(if terminal { 1 } else { 2 }),
            readers_done: Notify::new(),
            finished: AtomicBool::new(false),
            terminal_attachments: Mutex::new(TerminalAttachmentState {
                active: 0,
                process_finished: false,
                expectation: AttachmentExpectation::None,
            }),
            terminal_attachments_done: Notify::new(),
            container_log: if terminal { None } else { container_log },
            container_log_released: watch::channel(false).0,
        });
        Self::start_io(&session, io, input_rx);
        session
    }

    /// Build the control-side multiplexer around a boundary-owned admitted
    /// process. Process lifecycle and PTY operations remain delegated to the
    /// boundary process handle.
    #[must_use]
    pub fn from_boundary(
        attachment: ProcessAttachment,
        process: Arc<dyn BoundaryProcess>,
    ) -> Arc<Self> {
        let ProcessAttachment {
            stdin,
            stdout,
            stderr,
            terminal,
        } = attachment;
        let terminal_mode = terminal.is_some();
        let (input, mut input_rx) = tokio::sync::mpsc::channel(64);
        let session = Arc::new(Self {
            pid: 0,
            terminal: terminal_mode,
            input: MainInputSender { sender: input },
            output: OutputLog::with_lossless(true),
            input_owner: Mutex::new(None),
            input_closed: AtomicBool::new(false),
            next_owner: AtomicU64::new(1),
            pty_master: None,
            boundary_process: Some(process),
            boundary_terminal: terminal,
            readers_remaining: AtomicUsize::new(if terminal_mode { 1 } else { 2 }),
            readers_done: Notify::new(),
            finished: AtomicBool::new(false),
            terminal_attachments: Mutex::new(TerminalAttachmentState {
                active: 0,
                process_finished: false,
                expectation: AttachmentExpectation::None,
            }),
            terminal_attachments_done: Notify::new(),
            container_log: None,
            container_log_released: watch::channel(false).0,
        });
        let stdout_session = Arc::clone(&session);
        tokio::spawn(async move {
            let mut stdout = stdout;
            let mut buffer = [0u8; 4096];
            loop {
                match stdout.read(&mut buffer).await {
                    Ok(0) | Err(_) => break,
                    Ok(read) => {
                        if !stdout_session
                            .output
                            .publish_lossless(MainOutput::Stdout(Bytes::copy_from_slice(
                                &buffer[..read],
                            )))
                            .await
                            && !stdout_session.output.post_exit.load(Ordering::Acquire)
                        {
                            if let Some(process) = stdout_session.boundary_process.as_ref() {
                                let _ = process.terminate().await;
                            }
                            break;
                        }
                    }
                }
            }
            stdout_session.reader_finished();
        });
        if let Some(mut stderr) = stderr {
            let stderr_session = Arc::clone(&session);
            tokio::spawn(async move {
                let mut buffer = [0u8; 4096];
                loop {
                    match stderr.read(&mut buffer).await {
                        Ok(0) | Err(_) => break,
                        Ok(read) => {
                            if !stderr_session
                                .output
                                .publish_lossless(MainOutput::Stderr(Bytes::copy_from_slice(
                                    &buffer[..read],
                                )))
                                .await
                                && !stderr_session.output.post_exit.load(Ordering::Acquire)
                            {
                                if let Some(process) = stderr_session.boundary_process.as_ref() {
                                    let _ = process.terminate().await;
                                }
                                break;
                            }
                        }
                    }
                }
                stderr_session.reader_finished();
            });
        }
        tokio::spawn(async move {
            let mut stdin = stdin;
            while let Some(input) = input_rx.recv().await {
                match input {
                    MainInput::Data(data) => {
                        if stdin.write_all(&data).await.is_err() {
                            break;
                        }
                        let _ = stdin.flush().await;
                    }
                    MainInput::Close => break,
                }
            }
        });
        session
    }

    fn start_io(
        this: &Arc<Self>,
        io: ProcessIo,
        mut input_rx: tokio::sync::mpsc::Receiver<MainInput>,
    ) {
        match io {
            ProcessIo::Pty(master) => {
                // SAFETY: `master` owns a valid PTY descriptor and is moved into AsyncFd.
                // The descriptor is never closed or replaced while registered.
                #[allow(unsafe_code)]
                let master =
                    unsafe { AsyncFd::register(master) }.expect("register canonical PTY master");
                let master = Arc::new(master);
                let reader = Arc::clone(&master);
                let output = Arc::clone(this);
                tokio::spawn(async move {
                    let mut buffer = [0u8; 4096];
                    loop {
                        let Ok(mut ready) = reader.readable().await else {
                            break;
                        };
                        match ready.try_io(|inner| {
                            let mut file = inner.get_ref();
                            file.read(&mut buffer)
                        }) {
                            Ok(Ok(0) | Err(_)) => break,
                            Ok(Ok(read)) => output.publish(MainOutput::Stdout(
                                Bytes::copy_from_slice(&buffer[..read]),
                            )),
                            Err(_would_block) => {}
                        }
                    }
                    output.reader_finished();
                });
                tokio::spawn(async move {
                    while let Some(input) = input_rx.recv().await {
                        let MainInput::Data(data) = input else {
                            return;
                        };
                        let mut remaining = data.as_slice();
                        while !remaining.is_empty() {
                            let Ok(mut ready) = master.writable().await else {
                                return;
                            };
                            match ready.try_io(|inner| {
                                let mut file = inner.get_ref();
                                file.write(remaining)
                            }) {
                                Ok(Ok(0) | Err(_)) => return,
                                Ok(Ok(written)) => remaining = &remaining[written..],
                                Err(_would_block) => {}
                            }
                        }
                    }
                });
            }
            ProcessIo::Pipes {
                mut stdin,
                mut stdout,
                mut stderr,
            } => {
                let stdout_session = Arc::clone(this);
                tokio::spawn(async move {
                    let mut buffer = [0u8; 4096];
                    loop {
                        match stdout.read(&mut buffer).await {
                            Ok(0) | Err(_) => break,
                            Ok(read) => {
                                stdout_session
                                    .publish_agent(
                                        AgentStream::Stdout,
                                        Bytes::copy_from_slice(&buffer[..read]),
                                    )
                                    .await;
                            }
                        }
                    }
                    stdout_session.reader_finished();
                });
                let stderr_session = Arc::clone(this);
                tokio::spawn(async move {
                    let mut buffer = [0u8; 4096];
                    loop {
                        match stderr.read(&mut buffer).await {
                            Ok(0) | Err(_) => break,
                            Ok(read) => {
                                stderr_session
                                    .publish_agent(
                                        AgentStream::Stderr,
                                        Bytes::copy_from_slice(&buffer[..read]),
                                    )
                                    .await;
                            }
                        }
                    }
                    stderr_session.reader_finished();
                });
                tokio::spawn(async move {
                    while let Some(input) = input_rx.recv().await {
                        match input {
                            MainInput::Data(data) => {
                                if stdin.write_all(&data).await.is_err() {
                                    break;
                                }
                                let _ = stdin.flush().await;
                            }
                            MainInput::Close => break,
                        }
                    }
                });
            }
        }
    }

    fn publish(&self, event: MainOutput) {
        self.output.publish(event);
    }

    async fn publish_agent(&self, stream: AgentStream, data: Bytes) {
        self.publish(match stream {
            AgentStream::Stdout => MainOutput::Stdout(data.clone()),
            AgentStream::Stderr => MainOutput::Stderr(data.clone()),
        });
        if let Some(container_log) = &self.container_log {
            let mut released = self.container_log_released.subscribe();
            tokio::select! {
                () = container_log.send(stream, data) => {}
                _ = released.wait_for(|released| *released) => {}
            }
        }
    }

    fn reader_finished(&self) {
        if self.readers_remaining.fetch_sub(1, Ordering::AcqRel) == 1 {
            self.readers_done.notify_waiters();
        }
    }

    /// Publish the terminal event and retain the transport only when a real
    /// foreground attachment exists or the creating client declared one.
    ///
    /// Returns whether terminal delivery must complete before shutdown.
    pub async fn finish(&self, exit_code: i32, attachment_expected: bool) -> bool {
        if crate::launch_fd::scheduler_mode() {
            return self
                .finish_within(
                    exit_code,
                    attachment_expected,
                    Self::SCHEDULER_OUTPUT_DRAIN_TIMEOUT,
                )
                .await;
        }
        self.finish_with_timeout(
            exit_code,
            attachment_expected,
            Self::CONTAINER_LOG_DRAIN_TIMEOUT,
        )
        .await
    }

    /// Finish with every output wait bounded by `bound`: what the process
    /// left in its pipes is relayed, and output that a descendant still
    /// holds open no longer delays the exit (scheduler signal mode).
    async fn finish_within(
        &self,
        exit_code: i32,
        attachment_expected: bool,
        bound: std::time::Duration,
    ) -> bool {
        let _ = tokio::time::timeout(bound, self.wait_for_output_readers()).await;
        if let Some(container_log) = &self.container_log
            && tokio::time::timeout(bound, container_log.drain())
                .await
                .is_err()
        {
            self.container_log_released.send_replace(true);
        }
        self.complete_finish(exit_code, attachment_expected)
    }

    async fn finish_with_timeout(
        &self,
        exit_code: i32,
        attachment_expected: bool,
        container_log_timeout: std::time::Duration,
    ) -> bool {
        if let Some(container_log) = &self.container_log {
            let delivered = tokio::time::timeout(container_log_timeout, async {
                self.wait_for_output_readers().await;
                container_log.drain().await;
            })
            .await;
            if delivered.is_err() {
                self.container_log_released.send_replace(true);
            }
        }
        self.wait_for_output_readers().await;
        self.complete_finish(exit_code, attachment_expected)
    }

    /// Finish a remotely owned process without allowing descendants that keep
    /// inherited output descriptors open to block terminal publication forever.
    pub async fn finish_remote(&self, exit_code: i32, attachment_expected: bool) -> bool {
        self.finish_remote_with_timeout(
            exit_code,
            attachment_expected,
            Self::REMOTE_OUTPUT_DRAIN_TIMEOUT,
        )
        .await
    }

    async fn finish_remote_with_timeout(
        &self,
        exit_code: i32,
        attachment_expected: bool,
        timeout: std::time::Duration,
    ) -> bool {
        if self.output.lossless {
            // The pipe can contain parent bytes after the process exits. If
            // descendants keep it open beyond the drain deadline, report a
            // delivery failure rather than guessing where parent output ends.
            if tokio::time::timeout(timeout, self.wait_for_output_readers())
                .await
                .is_err()
            {
                self.output.stop_retaining_after_exit();
                self.output.fail();
            }
        } else {
            let _ = tokio::time::timeout(timeout, self.wait_for_output_readers()).await;
        }
        let code = if self.output.failed.load(Ordering::Acquire) {
            74
        } else {
            exit_code
        };
        self.complete_finish(code, attachment_expected)
    }

    #[must_use]
    pub fn output_failed(&self) -> bool {
        self.output.failed.load(Ordering::Acquire)
    }

    async fn wait_for_output_readers(&self) {
        let notified = self.readers_done.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if self.readers_remaining.load(Ordering::Acquire) != 0 {
            notified.await;
        }
    }

    fn complete_finish(&self, exit_code: i32, attachment_expected: bool) -> bool {
        let delivery_pending = {
            let mut state = self
                .terminal_attachments
                .lock()
                .expect("terminal attachment lock poisoned");
            state.process_finished = true;
            state.expectation = if attachment_expected {
                if state.active == 0 && state.expectation != AttachmentExpectation::Satisfied {
                    AttachmentExpectation::Pending
                } else {
                    AttachmentExpectation::Satisfied
                }
            } else {
                AttachmentExpectation::None
            };
            attachment_expected || state.active != 0
        };
        self.finished.store(true, Ordering::Release);
        self.publish(MainOutput::Exit(exit_code));
        delivery_pending
    }

    pub fn subscribe(&self) -> MainOutputCursor {
        self.output.subscribe()
    }

    /// Return the bounded output sequence range currently retained for a
    /// replacement supervisor. A nonzero first sequence is an explicit
    /// truncation watermark rather than silent data loss.
    #[must_use]
    pub fn output_window(&self) -> (u64, u64, bool) {
        let state = self
            .output
            .state
            .lock()
            .expect("main output log lock poisoned");
        let first_sequence = state
            .events
            .front()
            .map_or(state.next_sequence, |event| event.sequence);
        (first_sequence, state.next_sequence, first_sequence != 0)
    }

    /// Wait until the gateway durably acknowledges the main-process result.
    pub async fn wait_for_terminal_reported(&self) {
        let notified = self.output.terminal_reported_notify.notified();
        if self.output.terminal_reported.load(Ordering::Acquire) {
            return;
        }
        notified.await;
    }

    /// Release attached clients to receive their SSH exit status after the
    /// durable sandbox phase and exit code have been recorded.
    pub fn mark_terminal_reported(&self) {
        self.output.terminal_reported.store(true, Ordering::Release);
        self.output.terminal_reported_notify.notify_waiters();
    }

    /// Register a foreground main attachment while the process is live.
    pub fn begin_terminal_attachment(&self) -> Result<(), &'static str> {
        let mut state = self
            .terminal_attachments
            .lock()
            .expect("terminal attachment lock poisoned");
        if state.process_finished && state.expectation != AttachmentExpectation::Pending {
            return Err("canonical main process already finished");
        }
        state.active = state
            .active
            .checked_add(1)
            .expect("terminal attachment count exhausted");
        state.expectation = AttachmentExpectation::Satisfied;
        self.terminal_attachments_done.notify_waiters();
        Ok(())
    }

    /// Release a foreground main attachment after its SSH channel closes.
    pub fn end_terminal_attachment(&self) {
        let completed = {
            let mut state = self
                .terminal_attachments
                .lock()
                .expect("terminal attachment lock poisoned");
            debug_assert!(state.active != 0, "terminal attachment count underflow");
            if state.active == 0 {
                return;
            }
            state.active -= 1;
            state.active == 0
        };
        if completed {
            self.terminal_attachments_done.notify_waiters();
        }
    }

    /// Wait for the declared foreground attachment to start, then for every
    /// accepted attachment to close naturally.
    pub async fn wait_for_terminal_attachments(&self) {
        loop {
            let notified = self.terminal_attachments_done.notified();
            let complete = {
                let state = self
                    .terminal_attachments
                    .lock()
                    .expect("terminal attachment lock poisoned");
                state.active == 0 && state.expectation != AttachmentExpectation::Pending
            };
            if complete {
                return;
            }
            notified.await;
        }
    }

    /// Scheduler mode (brokered-openshell prototype): relay the launcher's
    /// standard input, which is the Slurm task's, to the canonical process,
    /// as the container log relays its output the other way. The end of that
    /// input closes the process's stdin, so a command that reads to the end
    /// of its input ends as it does under plain Slurm. Outside scheduler
    /// mode nothing starts and `source` is never read: stdin stays with an
    /// attached client.
    ///
    /// A dedicated thread, like the container log's forwarders: a read of a
    /// descriptor that may stay open and silent for the whole task must not
    /// hold a runtime worker or delay shutdown.
    ///
    /// The relay does not take the single-owner input lease. The supervisor's
    /// attachment takes that lease whenever it connects and fails without it,
    /// so a client attached through the gateway can still write to the same
    /// stdin.
    ///
    /// A read that fails for good is not the end of the input. The process's
    /// stdin is a pipe, which can only end, so the process cannot be shown
    /// the error: the relay logs it with the number of bytes relayed so far,
    /// calls `fail_workload`, and only then closes the process's stdin. A
    /// relay whose thread cannot start is the same failure, before the
    /// first byte.
    ///
    /// Returns where the relay stands, for [`launcher_input_failed`]. A read
    /// counts as in progress from before it starts until its result is
    /// recorded, in one step, so the exit path can wait for a read that may
    /// have failed already. So does the time before the relay's first look
    /// at its source. A later wait for the source to become readable does
    /// not.
    pub(crate) fn relay_launcher_input(
        self: &Arc<Self>,
        scheduler_mode: bool,
        source: impl LauncherSource,
        fail_workload: impl FnOnce() + Clone + Send + 'static,
    ) -> watch::Receiver<LauncherInput> {
        let thread = std::thread::Builder::new();
        self.relay_launcher_input_on(thread, scheduler_mode, source, fail_workload)
    }

    /// [`Self::relay_launcher_input`], on a thread that
    /// `relay_thread_builder` starts.
    fn relay_launcher_input_on(
        self: &Arc<Self>,
        relay_thread_builder: std::thread::Builder,
        scheduler_mode: bool,
        mut source: impl LauncherSource,
        fail_workload: impl FnOnce() + Clone + Send + 'static,
    ) -> watch::Receiver<LauncherInput> {
        if !scheduler_mode {
            return watch::channel(LauncherInput::Quiet).1;
        }
        let (verdict, relay) = watch::channel(LauncherInput::Reading);
        let input = self.input.sender.clone();
        let session = Arc::downgrade(self);
        let fail_unstarted = fail_workload.clone();
        let unstarted = verdict.clone();
        let spawned = relay_thread_builder
            .name("task-stdin".to_string())
            .spawn(move || {
                // Nobody is left to relay to: the queue's reader has gone
                // (the process closed its stdin), or the session is
                // finished (the process exited) or gone.
                let over = || {
                    input.is_closed() || session.upgrade().is_none_or(|session| session.finished())
                };
                let mut buffer = [0_u8; LAUNCHER_INPUT_CHUNK];
                let mut relayed = 0_usize;
                let mut looked = false;
                loop {
                    // The first look does not wait.
                    let readable = source.wait_until_readable(looked);
                    looked = true;
                    if !readable {
                        verdict.send_replace(LauncherInput::Quiet);
                        if over() {
                            return;
                        }
                        continue;
                    }
                    verdict.send_replace(LauncherInput::Reading);
                    let read = source.read_input(&mut buffer);
                    verdict.send_replace(match &read {
                        Err(error) if !tried_again(error) => LauncherInput::Failed,
                        _ => LauncherInput::Quiet,
                    });
                    match read {
                        Ok(0) => break,
                        Ok(read) => {
                            // Waits while the process is not reading; fails
                            // once it has closed its stdin or exited.
                            if input
                                .blocking_send(MainInput::Data(buffer[..read].to_vec()))
                                .is_err()
                            {
                                return;
                            }
                            relayed = relayed.saturating_add(read);
                        }
                        Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                        Err(error) if tried_again(&error) => {
                            // Slurm gives a task a blocking stdin; a
                            // nonblocking one is polled rather than closed.
                            if over() {
                                return;
                            }
                            std::thread::sleep(std::time::Duration::from_millis(20));
                        }
                        Err(error) => {
                            // Before the close below, so that the process is
                            // failed before it can read an end of input.
                            tracing::error!(
                                kind = ?error.kind(),
                                %error,
                                relayed_bytes = relayed,
                                "Task stdin relay: reading the launcher's standard input failed; \
                                 the workload's input is incomplete and the workload is ended"
                            );
                            fail_workload();
                            break;
                        }
                    }
                }
                if let Some(session) = session.upgrade() {
                    session.input_closed.store(true, Ordering::Release);
                }
                let _ = input.blocking_send(MainInput::Close);
            });
        if let Err(error) = spawned {
            // None of the input will arrive, and without the relay nothing
            // would close the process's stdin.
            tracing::error!(
                %error,
                "Task stdin relay: the relay's thread did not start; \
                 the workload's input is incomplete and the workload is ended"
            );
            unstarted.send_replace(LauncherInput::Failed);
            fail_unstarted();
            self.input_closed.store(true, Ordering::Release);
            let _ = self.input.sender.try_send(MainInput::Close);
        }
        relay
    }

    /// Scheduler mode: the workload was started with a standard input of its
    /// own that cannot be read ([`LauncherStdin::unreadable`]). Nothing is
    /// relayed to it and no client can write to it: the input is closed.
    pub(crate) fn close_unrelayed_input(&self) {
        self.input_closed.store(true, Ordering::Release);
        let _ = self.input.sender.try_send(MainInput::Close);
    }

    pub(crate) fn acquire_input(&self) -> Result<(u64, MainInputSender), &'static str> {
        if self.input_closed.load(Ordering::Acquire) {
            return Err("canonical process stdin closed");
        }
        let mut owner = self.input_owner.lock().expect("main input lock poisoned");
        if owner.is_some() {
            return Err("canonical main process already has an input owner");
        }
        let id = self.next_owner.fetch_add(1, Ordering::Relaxed);
        *owner = Some(id);
        Ok((id, self.input.clone()))
    }

    /// Acquire canonical input when it remains open. A replacement control may
    /// still attach output after a prior control intentionally closed stdin.
    pub(crate) fn acquire_input_if_open(
        &self,
    ) -> Result<Option<(u64, MainInputSender)>, &'static str> {
        match self.acquire_input() {
            Ok(input) => Ok(Some(input)),
            Err(_) if self.input_closed.load(Ordering::Acquire) => Ok(None),
            Err(error) => Err(error),
        }
    }

    pub(crate) fn release_input(&self, id: u64) {
        let mut owner = self.input_owner.lock().expect("main input lock poisoned");
        if *owner == Some(id) {
            *owner = None;
        }
    }

    #[cfg(test)]
    pub(crate) async fn close_input(&self, id: u64) {
        let permit = self.input.reserve().await.ok();
        self.close_input_reserved(id, permit);
    }

    /// Close stdin for input owner `id` through room reserved in the input
    /// queue, or without delivering the close once the queue is gone.
    /// Nothing here waits, so a caller can hold a short guard across it.
    pub(crate) fn close_input_reserved(&self, id: u64, permit: Option<MainInputPermit<'_>>) {
        let owns_input = {
            let mut owner = self.input_owner.lock().expect("main input lock poisoned");
            if *owner == Some(id) {
                *owner = None;
                true
            } else {
                false
            }
        };
        if owns_input
            && !self.input_closed.swap(true, Ordering::AcqRel)
            && let Some(MainInputPermit(permit)) = permit
        {
            permit.send(MainInput::Close);
        }
    }

    pub async fn resize(&self, columns: u32, rows: u32, pixel_width: u32, pixel_height: u32) {
        if let Some(terminal) = self.boundary_terminal.as_ref() {
            let _ = terminal
                .resize(
                    u16::try_from(columns.max(1)).unwrap_or(u16::MAX),
                    u16::try_from(rows.max(1)).unwrap_or(u16::MAX),
                )
                .await;
            return;
        }
        let Some(master) = self.pty_master.as_ref() else {
            return;
        };
        let winsize = Winsize {
            ws_row: u16::try_from(rows.max(1)).unwrap_or(u16::MAX),
            ws_col: u16::try_from(columns.max(1)).unwrap_or(u16::MAX),
            ws_xpixel: u16::try_from(pixel_width).unwrap_or(u16::MAX),
            ws_ypixel: u16::try_from(pixel_height).unwrap_or(u16::MAX),
        };
        let _ = rustix::termios::tcsetwinsize(master, winsize);
    }

    pub async fn signal_group(&self, signal: nix::sys::signal::Signal) -> Result<(), String> {
        if let Some(process) = self.boundary_process.as_ref() {
            let signal = match signal {
                nix::sys::signal::Signal::SIGHUP => BoundarySignal::Hup,
                nix::sys::signal::Signal::SIGINT => BoundarySignal::Int,
                nix::sys::signal::Signal::SIGKILL => BoundarySignal::Kill,
                nix::sys::signal::Signal::SIGTERM => BoundarySignal::Term,
                other => return Err(format!("boundary signal {other:?} is unsupported")),
            };
            return process
                .signal(signal)
                .await
                .map_err(|error| error.to_string());
        }
        let pid = i32::try_from(self.pid).unwrap_or(i32::MAX);
        nix::sys::signal::kill(nix::unistd::Pid::from_raw(-pid), signal)
            .map_err(|error| error.to_string())
    }

    #[must_use]
    pub const fn terminal(&self) -> bool {
        self.terminal
    }

    #[must_use]
    pub fn finished(&self) -> bool {
        self.finished.load(Ordering::Acquire)
    }
}

/// Where the relay of the launcher's standard input stands
/// ([`MainSession::relay_launcher_input`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum LauncherInput {
    /// No read is in progress and none has failed.
    Quiet,
    /// A read is in progress and may have failed already, or the relay has
    /// not looked at its source yet.
    Reading,
    /// A read failed for good, or the relay did not start.
    Failed,
}

/// Whether the relay has failed: the exit path asks once the workload has
/// ended, before it publishes a success. While a read is in progress the
/// answer waits for that read's result, for `bound` at most; a relay that
/// does not answer in that time is taken not to have failed.
pub(crate) async fn launcher_input_failed(
    relay: &mut watch::Receiver<LauncherInput>,
    bound: std::time::Duration,
) -> bool {
    let settled = relay.wait_for(|state| *state != LauncherInput::Reading);
    matches!(
        tokio::time::timeout(bound, settled).await,
        Ok(Ok(state)) if *state == LauncherInput::Failed
    )
}

/// A read error that is tried again rather than taken for a failure.
fn tried_again(error: &std::io::Error) -> bool {
    matches!(
        error.kind(),
        std::io::ErrorKind::Interrupted | std::io::ErrorKind::WouldBlock
    )
}

/// What the relay reads from: any reader, or a source that can wait for its
/// next read apart from making it.
pub(crate) trait LauncherSource: Send + 'static {
    /// Say whether [`Self::read_input`] has something to return at once
    /// (data, the end or an error), after waiting a while for it if `wait`.
    /// No read is in progress during this wait, so a silent source does not
    /// hold back the workload's exit. A plain reader cannot wait apart from
    /// reading.
    fn wait_until_readable(&mut self, _wait: bool) -> bool {
        true
    }

    fn read_input(&mut self, buffer: &mut [u8]) -> std::io::Result<usize>;
}

impl<R: Read + Send + 'static> LauncherSource for R {
    fn read_input(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        Read::read(self, buffer)
    }
}

/// A pause after a failed read of [`LauncherStdin`], for a test of the exit
/// path: the relay's thread held up before it records the failure.
#[cfg(test)]
pub(crate) static FAILED_READ_PAUSE_MILLIS: AtomicU64 = AtomicU64::new(0);

/// The most that one read of the launcher's input takes.
const LAUNCHER_INPUT_CHUNK: usize = 4096;

/// This process's standard input, read as the descriptor it is.
/// `std::io::stdin()` will not do: it reads a descriptor that is not open
/// for reading as an empty input.
#[derive(Default)]
pub(crate) struct LauncherStdin {
    /// What [`Self::look`] read, until the relay takes it as its first read.
    looked: Option<std::io::Result<Vec<u8>>>,
}

impl LauncherStdin {
    /// One look that does not wait, before the workload starts: nothing to
    /// read yet, or what one read returned (bytes, the end or an error).
    pub(crate) fn look() -> Self {
        let mut stdin = Self::default();
        if stdin.wait_until_readable(false) {
            let mut chunk = vec![0_u8; LAUNCHER_INPUT_CHUNK];
            stdin.looked = match stdin.read_input(&mut chunk) {
                Ok(read) => {
                    chunk.truncate(read);
                    Some(Ok(chunk))
                }
                Err(error) if tried_again(&error) => None,
                Err(error) => Some(Err(error)),
            };
        }
        stdin
    }

    /// The error of that look, if the descriptor could not be read even
    /// then.
    pub(crate) fn unreadable(&self) -> Option<&std::io::Error> {
        self.looked.as_ref()?.as_ref().err()
    }
}

impl LauncherSource for LauncherStdin {
    fn wait_until_readable(&mut self, wait: bool) -> bool {
        use std::os::fd::AsFd as _;

        if self.looked.is_some() {
            return true;
        }
        let stdin = std::io::stdin();
        // A descriptor that is not open for reading never becomes readable:
        // its read fails at once.
        if fcntl(stdin.as_raw_fd(), FcntlArg::F_GETFL).is_ok_and(|flags| {
            OFlag::from_bits_truncate(flags) & OFlag::O_ACCMODE == OFlag::O_WRONLY
        }) {
            return true;
        }
        let mut descriptors = [nix::poll::PollFd::new(
            stdin.as_fd(),
            nix::poll::PollFlags::POLLIN,
        )];
        // One second at a time, so that the relay can see that nobody is
        // left to relay to. An interrupted wait is not a readable source;
        // any other failure is left to the read to report.
        !matches!(
            nix::poll::poll(&mut descriptors, if wait { 1000_u16 } else { 0 }),
            Ok(0) | Err(nix::errno::Errno::EINTR)
        )
    }

    fn read_input(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        if let Some(looked) = self.looked.take() {
            let chunk = looked?;
            buffer[..chunk.len()].copy_from_slice(&chunk);
            return Ok(chunk.len());
        }
        let read = rustix::io::read(std::io::stdin(), buffer).map_err(std::io::Error::from);
        #[cfg(test)]
        if read.is_err() {
            let pause = FAILED_READ_PAUSE_MILLIS.load(Ordering::Relaxed);
            std::thread::sleep(std::time::Duration::from_millis(pause));
        }
        read
    }
}

pub(crate) fn set_nonblocking(file: &std::fs::File) -> Result<(), nix::errno::Errno> {
    let flags = fcntl(file.as_raw_fd(), FcntlArg::F_GETFL)?;
    let flags = OFlag::from_bits_truncate(flags);
    fcntl(
        file.as_raw_fd(),
        FcntlArg::F_SETFL(flags | OFlag::O_NONBLOCK),
    )?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use openshell_isolation_interface::contract::{
        BackendError, BoundaryExitStatus, BoundaryInput, BoundaryOutput,
    };

    struct TestBoundaryProcess {
        signals: Mutex<Vec<BoundarySignal>>,
    }

    #[async_trait::async_trait]
    impl BoundaryProcess for TestBoundaryProcess {
        async fn wait(&self) -> Result<BoundaryExitStatus, BackendError> {
            Ok(BoundaryExitStatus::Exited(0))
        }

        async fn signal(&self, signal: BoundarySignal) -> Result<(), BackendError> {
            self.signals.lock().unwrap().push(signal);
            Ok(())
        }

        async fn terminate(&self) -> Result<(), BackendError> {
            Ok(())
        }
    }

    struct TestBoundaryTerminal {
        size: Mutex<Option<(u16, u16)>>,
    }

    #[async_trait::async_trait]
    impl BoundaryTerminal for TestBoundaryTerminal {
        async fn resize(&self, cols: u16, rows: u16) -> Result<(), BackendError> {
            *self.size.lock().unwrap() = Some((cols, rows));
            Ok(())
        }
    }

    #[tokio::test]
    async fn boundary_attachment_drives_main_io_signal_and_terminal() {
        let (stdin, mut stdin_peer) = tokio::io::duplex(1024);
        let (stdout, mut stdout_peer) = tokio::io::duplex(1024);
        let process = Arc::new(TestBoundaryProcess {
            signals: Mutex::new(Vec::new()),
        });
        let terminal = Arc::new(TestBoundaryTerminal {
            size: Mutex::new(None),
        });
        let stdin: BoundaryInput = Box::new(stdin);
        let stdout: BoundaryOutput = Box::new(stdout);
        let attachment = ProcessAttachment {
            stdin,
            stdout,
            stderr: None,
            terminal: Some(terminal.clone()),
        };
        let session = MainSession::from_boundary(attachment, process.clone());
        let mut output = session.subscribe();

        stdout_peer.write_all(b"ready\n").await.unwrap();
        assert!(matches!(
            output.recv().await.unwrap(),
            MainOutput::Stdout(data) if data == b"ready\n"[..]
        ));

        let (owner, input) = session.acquire_input().unwrap();
        input.send(b"hello\n".to_vec()).await.unwrap();
        let mut received = [0_u8; 6];
        stdin_peer.read_exact(&mut received).await.unwrap();
        assert_eq!(&received, b"hello\n");
        session.close_input(owner).await;
        assert_eq!(
            tokio::time::timeout(
                std::time::Duration::from_secs(1),
                stdin_peer.read(&mut received)
            )
            .await
            .expect("boundary stdin close timed out")
            .expect("read boundary stdin EOF"),
            0
        );
        assert!(session.acquire_input().is_err());
        assert!(session.acquire_input_if_open().unwrap().is_none());

        session.resize(120, 40, 0, 0).await;
        assert_eq!(*terminal.size.lock().unwrap(), Some((120, 40)));
        session
            .signal_group(nix::sys::signal::Signal::SIGINT)
            .await
            .unwrap();
        assert_eq!(*process.signals.lock().unwrap(), vec![BoundarySignal::Int]);
    }

    #[test]
    fn input_lease_has_one_owner_and_can_be_reacquired() {
        let session = MainSession::inert();
        let (first, _) = session.acquire_input().expect("first owner");
        assert!(session.acquire_input().is_err());

        session.release_input(first);
        let (second, _) = session.acquire_input().expect("replacement owner");
        assert_ne!(first, second);
    }

    #[tokio::test]
    async fn subscribers_receive_replay_then_live_output() {
        let session = MainSession::inert();
        session.publish(MainOutput::Stdout(Bytes::from_static(b"before")));

        let mut output = session.subscribe();
        assert!(matches!(
            output.recv().await.expect("replayed output"),
            MainOutput::Stdout(data) if data == b"before"[..]
        ));

        session.publish(MainOutput::Stderr(Bytes::from_static(b"after")));
        assert!(matches!(
            output.recv().await.expect("live output"),
            MainOutput::Stderr(data) if data == b"after"[..]
        ));
    }

    #[tokio::test]
    async fn finish_without_attachment_does_not_defer_shutdown() {
        let session = MainSession::inert();
        assert!(!session.finish(0, false).await);
        assert!(session.finished());
        assert!(session.begin_terminal_attachment().is_err());
    }

    #[tokio::test]
    async fn terminal_report_acknowledgement_is_independent_from_delivery() {
        let session = MainSession::inert();

        assert!(
            tokio::time::timeout(
                std::time::Duration::from_millis(10),
                session.wait_for_terminal_reported(),
            )
            .await
            .is_err(),
            "draining output must not imply durable gateway persistence"
        );

        session.mark_terminal_reported();
        tokio::time::timeout(
            std::time::Duration::from_secs(1),
            session.wait_for_terminal_reported(),
        )
        .await
        .expect("durable report acknowledgement should wake waiter");
    }

    #[tokio::test]
    async fn finish_waits_for_an_active_attachment_to_close_naturally() {
        let session = MainSession::inert();
        session
            .begin_terminal_attachment()
            .expect("begin terminal attachment");
        assert!(session.finish(0, false).await);

        assert!(
            tokio::time::timeout(
                std::time::Duration::from_millis(10),
                session.wait_for_terminal_attachments(),
            )
            .await
            .is_err(),
            "an active attachment must keep terminal delivery open"
        );

        session.end_terminal_attachment();
        tokio::time::timeout(
            std::time::Duration::from_secs(1),
            session.wait_for_terminal_attachments(),
        )
        .await
        .expect("closing the attachment should wake the waiter");
    }

    #[tokio::test]
    async fn remote_finish_bounds_output_drain_before_publishing_exit() {
        let mut session = MainSession::inert();
        Arc::get_mut(&mut session)
            .expect("sole test session reference")
            .readers_remaining = AtomicUsize::new(1);
        let mut output = session.subscribe();

        session
            .finish_remote_with_timeout(19, false, std::time::Duration::from_millis(10))
            .await;

        assert!(matches!(
            output
                .recv()
                .await
                .expect("terminal status after bounded drain"),
            MainOutput::Exit(19)
        ));
    }

    /// Scheduler signal mode: a descendant that keeps the canonical
    /// process's output open no longer withholds its exit.
    #[tokio::test]
    async fn scheduler_finish_publishes_the_exit_while_a_descendant_holds_output() {
        let mut session = MainSession::inert();
        Arc::get_mut(&mut session)
            .expect("sole test session reference")
            .readers_remaining = AtomicUsize::new(1);
        let mut output = session.subscribe();

        tokio::time::timeout(
            std::time::Duration::from_secs(1),
            session.finish_within(3, false, std::time::Duration::from_millis(10)),
        )
        .await
        .expect("a bounded finish must not wait for the open output");

        assert!(matches!(
            output.recv().await.expect("terminal status"),
            MainOutput::Exit(3)
        ));
    }

    #[tokio::test]
    async fn lossless_finish_keeps_parent_status_when_output_pipe_closes() {
        let mut session = MainSession::inert();
        let inner = Arc::get_mut(&mut session).expect("sole test session reference");
        inner.output = OutputLog::with_lossless(true);
        inner.readers_remaining.store(1, Ordering::Release);
        let mut output = session.subscribe();
        assert!(
            session
                .output
                .publish_lossless(MainOutput::Stdout(Bytes::from_static(b"ok\n")))
                .await
        );
        assert!(matches!(
            output.recv().await.unwrap(),
            MainOutput::Stdout(data) if data == b"ok\n"[..]
        ));
        session.reader_finished();

        session
            .finish_remote_with_timeout(0, false, std::time::Duration::from_millis(10))
            .await;
        assert!(!session.output_failed());
        assert!(matches!(output.recv().await.unwrap(), MainOutput::Exit(0)));
    }

    #[tokio::test]
    async fn lossless_finish_preserves_pending_output_for_paused_reader() {
        let mut session = MainSession::inert();
        let inner = Arc::get_mut(&mut session).expect("sole test session reference");
        inner.output = OutputLog::with_lossless(true);
        inner.readers_remaining.store(1, Ordering::Release);
        let mut output = session.subscribe();
        assert!(
            session
                .output
                .publish_lossless(MainOutput::Stdout(Bytes::from_static(b"pending")))
                .await
        );
        session.reader_finished();
        let wait_session = session.clone();
        let finish = tokio::spawn(async move {
            wait_session
                .finish_remote_with_timeout(0, false, std::time::Duration::from_millis(10))
                .await;
        });
        tokio::time::timeout(std::time::Duration::from_secs(1), finish)
            .await
            .expect("paused reader must not extend the drain indefinitely")
            .unwrap();
        assert!(matches!(
            output.recv().await.unwrap(),
            MainOutput::Stdout(data) if data == b"pending"[..]
        ));
        assert!(!session.output_failed());
        assert!(matches!(output.recv().await.unwrap(), MainOutput::Exit(0)));
    }

    #[tokio::test]
    async fn lossless_finish_fails_when_descendant_keeps_writing() {
        let mut session = MainSession::inert();
        let inner = Arc::get_mut(&mut session).expect("sole test session reference");
        inner.output = OutputLog::with_lossless(true);
        inner.readers_remaining.store(1, Ordering::Release);
        let mut output = session.subscribe();
        let writer_log = session.output.clone();
        let writer = tokio::spawn(async move {
            loop {
                assert!(
                    writer_log
                        .publish_lossless(MainOutput::Stdout(Bytes::from_static(b"tick\n")))
                        .await
                );
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            }
        });
        let reader = tokio::spawn(async move {
            loop {
                match output.recv().await {
                    Ok(MainOutput::Exit(code)) => return code,
                    Err(_) => return 74,
                    Ok(_) => {}
                }
            }
        });

        tokio::time::timeout(
            std::time::Duration::from_secs(1),
            session.finish_remote_with_timeout(0, false, std::time::Duration::from_millis(30)),
        )
        .await
        .expect("descendant output must not extend the drain deadline");
        assert_eq!(reader.await.unwrap(), 74);
        writer.abort();
        assert!(session.output_failed());
    }

    #[tokio::test]
    async fn lossless_failed_exec_ignores_later_descendant_output() {
        let mut session = MainSession::inert();
        let inner = Arc::get_mut(&mut session).expect("sole test session reference");
        inner.output = OutputLog::with_lossless(true);
        inner.readers_remaining.store(1, Ordering::Release);
        let mut output = session.subscribe();
        session
            .finish_remote_with_timeout(0, false, std::time::Duration::from_millis(10))
            .await;
        assert!(output.recv().await.is_err());
        drop(output);
        let window = session.output_window();
        for _ in 0..(2 * OUTPUT_BUFFER_BYTES / 4096) {
            assert!(
                session
                    .output
                    .publish_lossless(MainOutput::Stdout(Bytes::from(vec![b'x'; 4096])))
                    .await
            );
        }
        assert_eq!(session.output_window(), window);
        assert!(session.output_failed());
    }

    #[tokio::test]
    async fn lossless_finish_drains_large_output_before_success() {
        let mut session = MainSession::inert();
        let inner = Arc::get_mut(&mut session).expect("sole test session reference");
        inner.output = OutputLog::with_lossless(true);
        inner.readers_remaining.store(1, Ordering::Release);
        let mut output = session.subscribe();
        let writer_log = session.output.clone();
        let writer_session = session.clone();
        let writer = tokio::spawn(async move {
            for _ in 0..(2 * OUTPUT_BUFFER_BYTES / 4096) {
                assert!(
                    writer_log
                        .publish_lossless(MainOutput::Stdout(Bytes::from(vec![b'x'; 4096])))
                        .await
                );
            }
            writer_session.reader_finished();
        });
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        let finish_session = session.clone();
        let finish = tokio::spawn(async move {
            finish_session
                .finish_remote_with_timeout(0, false, std::time::Duration::from_secs(5))
                .await;
        });
        let mut bytes = 0;
        loop {
            match output.recv().await.unwrap() {
                MainOutput::Stdout(data) => {
                    bytes += data.len();
                    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                }
                MainOutput::Exit(0) => break,
                other => panic!("unexpected output: {other:?}"),
            }
        }
        writer.await.unwrap();
        finish.await.unwrap();
        assert_eq!(bytes, 2 * OUTPUT_BUFFER_BYTES);
        assert!(!session.output_failed());
    }

    #[tokio::test]
    async fn declared_attachment_waits_for_connection_then_natural_close() {
        let session = MainSession::inert();
        assert!(session.finish(0, true).await);

        assert!(
            tokio::time::timeout(
                std::time::Duration::from_millis(10),
                session.wait_for_terminal_attachments(),
            )
            .await
            .is_err(),
            "declared attachment must connect before delivery is complete"
        );

        session
            .begin_terminal_attachment()
            .expect("declared post-exit attachment");
        session.end_terminal_attachment();
        tokio::time::timeout(
            std::time::Duration::from_secs(1),
            session.wait_for_terminal_attachments(),
        )
        .await
        .expect("natural attachment close should complete delivery");
    }

    #[tokio::test]
    async fn exit_is_retained_in_the_output_log() {
        let session = MainSession::inert();
        let _ = session.finish(0, false).await;

        let mut output = session.subscribe();
        assert!(matches!(
            output.recv().await.expect("replayed exit"),
            MainOutput::Exit(0)
        ));
    }

    #[tokio::test]
    async fn slow_subscriber_reports_evicted_events_then_resumes() {
        let session = MainSession::inert();
        let mut output = session.subscribe();
        let chunk = Bytes::from(vec![0; 4096]);
        for _ in 0..=(OUTPUT_BUFFER_BYTES / chunk.len()) {
            session.publish(MainOutput::Stdout(chunk.clone()));
        }

        let lag = output.recv().await.expect_err("oldest event was evicted");
        assert_eq!(lag.skipped, 1);
        assert!(matches!(
            output.recv().await.expect("resume at oldest retained event"),
            MainOutput::Stdout(data) if data.len() == chunk.len()
        ));
    }

    #[tokio::test]
    async fn exec_output_waits_for_a_slow_subscriber_without_dropping_bytes() {
        let log = OutputLog::with_lossless(true);
        let chunk = Bytes::from(vec![b'x'; 4096]);
        let writer_log = log.clone();
        let writer = tokio::spawn(async move {
            for _ in 0..(4 * OUTPUT_BUFFER_BYTES / chunk.len()) {
                assert!(
                    writer_log
                        .publish_lossless(MainOutput::Stdout(chunk.clone()))
                        .await
                );
            }
        });

        // Let the producer fill the bounded queue before attaching a reader.
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        assert!(!writer.is_finished());
        let mut reader = log.subscribe();
        let read = async {
            let mut total = 0;
            while total < 4 * OUTPUT_BUFFER_BYTES {
                match reader
                    .recv()
                    .await
                    .expect("exec output must not be skipped")
                {
                    MainOutput::Stdout(data) => {
                        assert!(data.iter().all(|byte| *byte == b'x'));
                        total += data.len();
                        tokio::task::yield_now().await;
                    }
                    other => panic!("unexpected output: {other:?}"),
                }
            }
            total
        };
        let bytes = tokio::time::timeout(std::time::Duration::from_secs(5), read)
            .await
            .expect("lossless output stalled");
        writer.await.expect("writer failed");
        assert_eq!(bytes, 4 * OUTPUT_BUFFER_BYTES);
        assert!(!log.failed.load(Ordering::Acquire));
        let mut replay = log.subscribe();
        assert!(matches!(
            replay.recv().await.expect("recent exec output remains available"),
            MainOutput::Stdout(data) if data == b"x".repeat(4096)
        ));
    }

    #[tokio::test]
    async fn exec_output_stall_is_reported_as_failure() {
        let log = OutputLog::with_lossless(true);
        let event = MainOutput::Stdout(Bytes::from(vec![b'x'; 4096]));
        for _ in 0..(OUTPUT_BUFFER_BYTES / 4096) {
            assert!(log.publish_lossless(event.clone()).await);
        }
        // An attachment that never consumes output must not permit a success.
        assert!(
            !log.publish_lossless_with_timeout(event, std::time::Duration::from_millis(10))
                .await
        );
        let mut reader = log.subscribe();
        assert!(reader.recv().await.is_err());
    }

    #[tokio::test]
    async fn terminal_pump_reads_output_and_writes_input() {
        let (session, mut slave) = MainSession::terminal_for_test();
        set_nonblocking(&slave).expect("set test PTY slave nonblocking");
        let mut output = session.subscribe();

        slave
            .write_all(b"process output")
            .expect("write PTY output");
        let event = tokio::time::timeout(std::time::Duration::from_secs(1), output.recv())
            .await
            .expect("PTY output timed out")
            .expect("PTY output was retained");
        assert!(matches!(
            event,
            MainOutput::Stdout(data) if data == b"process output"[..]
        ));

        let (owner, input) = session.acquire_input().expect("acquire PTY input");
        input
            .send(b"client input\n".to_vec())
            .await
            .expect("queue PTY input");
        let mut received = [0; 64];
        let read = tokio::time::timeout(std::time::Duration::from_secs(1), async {
            loop {
                match slave.read(&mut received) {
                    Ok(read) => break read,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        tokio::task::yield_now().await;
                    }
                    Err(error) => panic!("read PTY input: {error}"),
                }
            }
        })
        .await
        .expect("PTY input timed out");
        assert_eq!(&received[..read], b"client input\n");
        session.release_input(owner);
    }

    #[tokio::test]
    async fn terminal_output_is_not_copied_to_the_container_log() {
        let (log, stdout, stderr) = crate::container_log::test_support::capture_log();
        let pty = nix::pty::openpty(None, None).expect("open test PTY");
        let mut slave = std::fs::File::from(pty.slave);
        let session = MainSession::new(
            ProcessIo::Pty(std::fs::File::from(pty.master)),
            1,
            Some(log.agent_output()),
        );
        let mut output = session.subscribe();

        slave.write_all(b"agent output").expect("write PTY output");
        let event = tokio::time::timeout(std::time::Duration::from_secs(1), output.recv())
            .await
            .expect("PTY output timed out")
            .expect("PTY output was retained");
        assert!(matches!(event, MainOutput::Stdout(data) if data == b"agent output"[..]));
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        assert_eq!(stdout.contents(), "");
        assert_eq!(stderr.contents(), "");
    }

    #[tokio::test]
    async fn piped_output_is_copied_to_the_matching_container_stream() {
        let (log, stdout, stderr) = crate::container_log::test_support::capture_log();
        let mut child = tokio::process::Command::new("sh")
            .args(["-c", "printf 'to stdout\\n'; printf 'to stderr\\n' >&2"])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn test process");
        let io = ProcessIo::Pipes {
            stdin: child.stdin.take().expect("stdin"),
            stdout: child.stdout.take().expect("stdout"),
            stderr: child.stderr.take().expect("stderr"),
        };
        let session = MainSession::new(io, child.id().unwrap_or(0), Some(log.agent_output()));
        let _ = child.wait().await;
        session.wait_for_output_readers().await;

        assert_eq!(stdout.wait_for("to stdout\n").await, "to stdout\n");
        assert_eq!(stderr.wait_for("to stderr\n").await, "to stderr\n");
    }

    #[tokio::test]
    async fn finish_waits_for_output_to_reach_the_container_log() {
        let gate = crate::container_log::test_support::Gate::default();
        let (log, stdout, _stderr) = crate::container_log::test_support::gated_capture_log(&gate);
        let mut child = tokio::process::Command::new("sh")
            .args(["-c", "printf 'last words\\n'"])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn test process");
        let io = ProcessIo::Pipes {
            stdin: child.stdin.take().expect("stdin"),
            stdout: child.stdout.take().expect("stdout"),
            stderr: child.stderr.take().expect("stderr"),
        };
        let session = MainSession::new(io, child.id().unwrap_or(0), Some(log.agent_output()));
        let _ = child.wait().await;
        let finish = tokio::spawn({
            let session = session.clone();
            async move { session.finish(1, false).await }
        });
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert!(!finish.is_finished());

        gate.open();
        finish.await.expect("finish task");
        assert_eq!(stdout.contents(), "last words\n");
    }

    fn spawn_piped(script: &str) -> (tokio::process::Child, ProcessIo) {
        let mut child = tokio::process::Command::new("sh")
            .args(["-c", script])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("spawn test process");
        let io = ProcessIo::Pipes {
            stdin: child.stdin.take().expect("stdin"),
            stdout: child.stdout.take().expect("stdout"),
            stderr: child.stderr.take().expect("stderr"),
        };
        (child, io)
    }

    #[tokio::test]
    async fn finish_releases_readers_blocked_on_a_stalled_container_log() {
        let gate = crate::container_log::test_support::Gate::default();
        let (log, _stdout, _stderr) = crate::container_log::test_support::gated_capture_log(&gate);
        let (child, io) = spawn_piped("head -c 1048576 /dev/zero");
        let session = MainSession::new(io, child.id().unwrap_or(0), Some(log.agent_output()));

        let finished = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            session.finish_with_timeout(1, false, std::time::Duration::from_millis(50)),
        )
        .await;
        assert!(
            finished.is_ok(),
            "finish waited on the stalled container log"
        );
        gate.open();
    }

    #[tokio::test]
    async fn stderr_and_attachments_flow_while_stdout_log_is_stalled() {
        let gate = crate::container_log::test_support::Gate::default();
        let (log, _stdout, stderr) = crate::container_log::test_support::gated_capture_log(&gate);
        let (child, io) = spawn_piped(
            "head -c 1048576 /dev/zero & for i in $(seq 1 100); do echo tick >&2; sleep 0.05; done",
        );
        let session = MainSession::new(io, child.id().unwrap_or(0), Some(log.agent_output()));
        let mut output = session.subscribe();

        let replayed = tokio::time::timeout(std::time::Duration::from_secs(3), async {
            let mut ticks = 0;
            while ticks < 20 {
                if let Ok(MainOutput::Stderr(data)) = output.recv().await {
                    ticks += data.windows(4).filter(|window| window == b"tick").count();
                }
            }
        })
        .await;
        assert!(replayed.is_ok(), "attachment stopped receiving stderr");
        let logged = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while stderr.contents().matches("tick").count() < 20 {
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            }
        })
        .await;
        assert!(logged.is_ok(), "container stderr stopped receiving output");
        gate.open();
    }

    #[tokio::test]
    async fn attachments_receive_output_waiting_on_a_stalled_container_log() {
        let gate = crate::container_log::test_support::Gate::default();
        let (log, _stdout, _stderr) = crate::container_log::test_support::gated_capture_log(&gate);
        let sink = log.agent_output();
        let (child, io) = spawn_piped("sleep 5");
        let session = MainSession::new(io, child.id().unwrap_or(0), Some(sink.clone()));
        let saturate = tokio::spawn(async move {
            loop {
                sink.send(AgentStream::Stdout, Bytes::from_static(b"x"))
                    .await;
            }
        });
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;

        let mut output = session.subscribe();
        let publisher = tokio::spawn({
            let session = session.clone();
            async move {
                session
                    .publish_agent(AgentStream::Stdout, Bytes::from_static(b"marker"))
                    .await;
            }
        });
        let received = tokio::time::timeout(std::time::Duration::from_secs(1), async {
            loop {
                if let Ok(MainOutput::Stdout(data)) = output.recv().await
                    && data == b"marker"[..]
                {
                    break;
                }
            }
        })
        .await;
        assert!(
            received.is_ok(),
            "attachment waited on the stalled container log"
        );
        saturate.abort();
        publisher.abort();
        gate.open();
    }

    /// A relay source that counts the reads it serves. Its second half
    /// resolves once the relay has let go of the source.
    struct WatchedSource<R> {
        inner: R,
        reads: Arc<AtomicUsize>,
        _released: tokio::sync::oneshot::Sender<()>,
    }

    impl<R: Read> Read for WatchedSource<R> {
        fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
            self.reads.fetch_add(1, Ordering::AcqRel);
            self.inner.read(buffer)
        }
    }

    fn watched<R: Read>(
        inner: R,
    ) -> (
        WatchedSource<R>,
        Arc<AtomicUsize>,
        tokio::sync::oneshot::Receiver<()>,
    ) {
        let reads = Arc::new(AtomicUsize::new(0));
        let (released, release) = tokio::sync::oneshot::channel();
        let source = WatchedSource {
            inner,
            reads: Arc::clone(&reads),
            _released: released,
        };
        (source, reads, release)
    }

    /// The first `count` bytes of the process's stdout.
    async fn stdout_bytes(output: &mut MainOutputCursor, count: usize) -> Vec<u8> {
        let mut received = Vec::new();
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while received.len() < count {
                if let Ok(MainOutput::Stdout(data)) = output.recv().await {
                    received.extend_from_slice(&data);
                }
            }
        })
        .await
        .expect("the process did not receive the launcher's input");
        received
    }

    async fn exit_within_five_seconds(
        child: &mut tokio::process::Child,
        otherwise: &str,
    ) -> std::process::ExitStatus {
        tokio::time::timeout(std::time::Duration::from_secs(5), child.wait())
            .await
            .expect(otherwise)
            .expect("wait for the test process")
    }

    /// What a relay is given to fail the process with: it only counts its
    /// calls.
    fn counted_failure() -> (impl FnOnce() + Clone + Send + 'static, Arc<AtomicUsize>) {
        let calls = Arc::new(AtomicUsize::new(0));
        let counter = Arc::clone(&calls);
        let failure = move || {
            counter.fetch_add(1, Ordering::AcqRel);
        };
        (failure, calls)
    }

    /// Control for the relay tests below: with no relay nothing closes the
    /// process's stdin, so a command that reads to end of input never ends.
    #[tokio::test]
    async fn stdin_stays_open_without_a_launcher_relay() {
        let (mut child, io) = spawn_piped("cat");
        let _session = MainSession::new(io, child.id().unwrap_or(0), None);
        assert!(
            tokio::time::timeout(std::time::Duration::from_millis(300), child.wait())
                .await
                .is_err(),
            "cat ended although nothing closed its stdin"
        );
    }

    #[tokio::test]
    async fn launcher_input_reaches_the_process_and_its_end_closes_stdin() {
        let (mut child, io) = spawn_piped("cat");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let mut output = session.subscribe();

        let (failure, failures) = counted_failure();

        session.relay_launcher_input(
            true,
            std::io::Cursor::new(b"line1\nline2\n".to_vec()),
            failure,
        );

        assert_eq!(stdout_bytes(&mut output, 12).await, b"line1\nline2\n");
        let status = exit_within_five_seconds(
            &mut child,
            "the end of the launcher's input did not close the process's stdin",
        )
        .await;
        assert!(status.success());
        assert!(session.acquire_input_if_open().unwrap().is_none());
        assert_eq!(
            failures.load(Ordering::Acquire),
            0,
            "the end of the launcher's input failed the process"
        );
    }

    #[tokio::test]
    async fn an_empty_launcher_input_closes_stdin_at_once() {
        let (mut child, io) = spawn_piped("cat; echo after-eof");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let mut output = session.subscribe();

        session.relay_launcher_input(true, std::io::empty(), || ());

        let status = exit_within_five_seconds(
            &mut child,
            "an empty launcher input did not close the process's stdin",
        )
        .await;
        assert!(status.success());
        assert_eq!(stdout_bytes(&mut output, 10).await, b"after-eof\n");
        assert!(session.acquire_input_if_open().unwrap().is_none());
    }

    /// Outside scheduler mode no relay starts: the source is never read and
    /// the process's stdin stays open for an attached client. This test
    /// process adopted no launch descriptors, so the runtime's own switch
    /// answers here as it does for a launch with path inputs.
    #[tokio::test]
    async fn launcher_input_is_not_relayed_outside_scheduler_mode() {
        assert!(!crate::launch_fd::scheduler_mode());
        let (mut child, io) = spawn_piped("cat");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let (source, reads, released) = watched(std::io::empty());

        session.relay_launcher_input(crate::launch_fd::scheduler_mode(), source, || ());

        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), released)
            .await
            .expect("the source was not let go");
        assert_eq!(
            reads.load(Ordering::Acquire),
            0,
            "the launcher's input was read outside scheduler mode"
        );
        assert!(
            tokio::time::timeout(std::time::Duration::from_millis(300), child.wait())
                .await
                .is_err(),
            "the process's stdin was closed outside scheduler mode"
        );
        assert!(session.acquire_input_if_open().unwrap().is_some());
    }

    #[tokio::test]
    async fn launcher_input_relay_ends_when_the_process_exits_first() {
        // A source that never ends, as an idle terminal or pipe never does.
        let (mut child, io) = spawn_piped("head -c 4");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let mut output = session.subscribe();
        let (source, _reads, released) = watched(std::io::repeat(b'x'));

        session.relay_launcher_input(true, source, || ());

        assert_eq!(stdout_bytes(&mut output, 4).await, b"xxxx");
        let status = exit_within_five_seconds(&mut child, "the process did not exit").await;
        assert!(status.success());
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), released)
            .await
            .expect("the relay kept its source after the process had gone");
    }

    use std::os::unix::net::UnixStream;

    /// A nonblocking source that holds `sent` and then stays open and silent,
    /// and the end of it that keeps it open.
    fn silent_source(sent: &[u8]) -> (UnixStream, UnixStream) {
        let (reader, mut peer) = UnixStream::pair().expect("a socket pair");
        reader.set_nonblocking(true).expect("a nonblocking source");
        peer.write_all(sent).expect("fill the source");
        (reader, peer)
    }

    /// Once the process has exited and its session is finished, as
    /// `SpawnedAgent::wait` finishes it, the relay stops polling a silent
    /// source and lets go of it.
    #[tokio::test]
    async fn launcher_input_relay_ends_when_the_process_exits_and_its_source_is_silent() {
        let (reader, _peer) = silent_source(b"xxxx");
        let (mut child, io) = spawn_piped("head -c 4");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let mut output = session.subscribe();
        let (source, _reads, released) = watched(reader);

        session.relay_launcher_input(true, source, || ());

        assert_eq!(stdout_bytes(&mut output, 4).await, b"xxxx");
        let status = exit_within_five_seconds(&mut child, "the process did not exit").await;
        let _ = session.finish(status.code().unwrap_or(1), false).await;
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), released)
            .await
            .expect("the relay went on polling its silent source after the process had gone");
    }

    /// The same once a client has closed the process's stdin, whether or not
    /// the process has exited: the session here is never finished.
    #[tokio::test]
    async fn launcher_input_relay_ends_when_stdin_is_closed_and_its_source_is_silent() {
        let (reader, _peer) = silent_source(b"");
        let (child, io) = spawn_piped("cat");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let (source, _reads, released) = watched(reader);

        session.relay_launcher_input(true, source, || ());

        let (owner, _input) = session.acquire_input().expect("the input lease");
        session.close_input(owner).await;
        let _ = tokio::time::timeout(std::time::Duration::from_secs(5), released)
            .await
            .expect("the relay went on polling its silent source after stdin was closed");
    }

    /// A relay whose thread cannot start (here a stack no address space
    /// holds) delivers none of the input: it fails the process, as a failed
    /// read does, and closes the process's stdin.
    #[tokio::test]
    async fn a_relay_thread_that_cannot_start_fails_the_process() {
        let (mut child, io) = spawn_piped("cat");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let (failure, failures) = counted_failure();

        let relay = session.relay_launcher_input_on(
            std::thread::Builder::new().stack_size(1 << 62),
            true,
            std::io::Cursor::new(b"unread".to_vec()),
            failure,
        );

        assert_eq!(
            failures.load(Ordering::Acquire),
            1,
            "a relay that did not start did not fail the process"
        );
        assert_eq!(*relay.borrow(), LauncherInput::Failed);
        exit_within_five_seconds(&mut child, "the process's stdin stayed open").await;
        assert!(session.acquire_input_if_open().unwrap().is_none());
    }

    /// An input that is not relayed is closed to the process and to clients.
    #[tokio::test]
    async fn an_unrelayed_input_is_closed() {
        let (mut child, io) = spawn_piped("cat");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);

        session.close_unrelayed_input();

        exit_within_five_seconds(&mut child, "the process's stdin stayed open").await;
        assert!(session.acquire_input_if_open().unwrap().is_none());
    }

    /// The exit path's question waits, for its bound at most, while the relay
    /// has not looked at its source yet and while a read is in progress,
    /// which may have failed already.
    #[tokio::test]
    async fn the_verdict_waits_for_the_first_look_and_for_a_read_in_progress() {
        /// A source whose first look and whose read each end when told to.
        /// The read says that it has begun, and fails.
        struct Gated(
            std::sync::mpsc::Receiver<()>,
            Option<tokio::sync::oneshot::Sender<()>>,
        );

        impl LauncherSource for Gated {
            fn wait_until_readable(&mut self, _wait: bool) -> bool {
                self.0.recv().is_ok()
            }

            fn read_input(&mut self, _buffer: &mut [u8]) -> std::io::Result<usize> {
                drop(self.1.take());
                let _ = self.0.recv();
                Err(std::io::Error::other("fixture read failure"))
            }
        }

        let (child, io) = spawn_piped("cat");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let (go_on, gate) = std::sync::mpsc::channel();
        let (begun, mut begins) = tokio::sync::oneshot::channel();
        let mut relay = session.relay_launcher_input(true, Gated(gate, Some(begun)), || ());
        let bound = std::time::Duration::from_millis(200);

        for (waited_for, release) in [("the relay's first look", true), ("the read", false)] {
            let asked = std::time::Instant::now();
            assert!(!launcher_input_failed(&mut relay, bound).await);
            assert!(
                asked.elapsed() >= bound,
                "the verdict did not wait for {waited_for}"
            );
            if release {
                go_on.send(()).expect("end the first look");
                let _ = (&mut begins).await;
            }
        }
        go_on.send(()).expect("end the read");
        assert!(
            launcher_input_failed(&mut relay, std::time::Duration::from_secs(5)).await,
            "the read's failure was missed"
        );
    }

    /// A read that was interrupted, or that found a nonblocking descriptor
    /// empty, is tried again: neither is the end of the input.
    #[tokio::test]
    async fn launcher_input_relay_retries_an_interrupted_or_empty_read() {
        struct Stuttering(VecDeque<std::io::Result<&'static [u8]>>);

        impl Read for Stuttering {
            fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
                match self.0.pop_front() {
                    Some(Ok(data)) => {
                        buffer[..data.len()].copy_from_slice(data);
                        Ok(data.len())
                    }
                    Some(Err(error)) => Err(error),
                    None => Ok(0),
                }
            }
        }

        let (mut child, io) = spawn_piped("cat");
        let session = MainSession::new(io, child.id().unwrap_or(0), None);
        let mut output = session.subscribe();
        let (failure, failures) = counted_failure();

        session.relay_launcher_input(
            true,
            Stuttering(VecDeque::from([
                Err(std::io::ErrorKind::Interrupted.into()),
                Ok(&b"one\n"[..]),
                Err(std::io::ErrorKind::WouldBlock.into()),
                Ok(&b"two\n"[..]),
            ])),
            failure,
        );

        assert_eq!(stdout_bytes(&mut output, 8).await, b"one\ntwo\n");
        let status = exit_within_five_seconds(
            &mut child,
            "the end of the launcher's input did not close the process's stdin",
        )
        .await;
        assert!(status.success());
        assert_eq!(
            failures.load(Ordering::Acquire),
            0,
            "a read that is tried again failed the process"
        );
    }

    /// A read that fails for good is not the end of the input. The relay
    /// fails the process and only then closes its stdin, so `cat` does not
    /// end as if it had copied its whole input.
    #[tokio::test]
    async fn a_failed_read_of_the_launcher_input_fails_the_process() {
        struct Failing;

        impl Read for Failing {
            fn read(&mut self, _buffer: &mut [u8]) -> std::io::Result<usize> {
                Err(std::io::Error::other("fixture read failure"))
            }
        }

        let (mut child, io) = spawn_piped("cat");
        let pid = child.id().expect("the test process's pid");
        let session = MainSession::new(io, pid, None);
        let failures = Arc::new(AtomicUsize::new(0));
        let failed = Arc::clone(&failures);

        // Three bytes, then the failure. The process is failed as
        // `spawn_workload` fails a workload, with SIGTERM.
        session.relay_launcher_input(true, Read::chain(&b"abc"[..], Failing), move || {
            failed.fetch_add(1, Ordering::AcqRel);
            let process = nix::unistd::Pid::from_raw(i32::try_from(pid).expect("a pid"));
            nix::sys::signal::kill(process, nix::sys::signal::Signal::SIGTERM)
                .expect("signal the test process");
        });

        let status = exit_within_five_seconds(
            &mut child,
            "the process went on after a read of the launcher's input had failed",
        )
        .await;
        assert!(
            !status.success(),
            "a failed read of the launcher's input ended the process as the end of its input does"
        );
        assert_eq!(failures.load(Ordering::Acquire), 1);
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while !session.input_closed.load(Ordering::Acquire) {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("the relay left the process's stdin open after the failed read");
    }
}
