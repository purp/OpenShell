// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

//! Launch inputs by inherited descriptor (brokered-openshell prototype; not an
//! upstream `OpenShell` option).
//!
//! A scheduler launcher can start the runtime from a descriptor that a root
//! plugin opened, so that no path inside the workload's container names the
//! runtime, its bootstrap or its control channel. The node agent then hands
//! over two descriptors:
//!
//! - `--bootstrap-fd N`: a Unix stream socket from the launcher. Over it, and
//!   only after this process has hardened itself, arrives (`SCM_RIGHTS`) a
//!   sealed memfd holding one JSON bundle with the boundary configuration, its
//!   TLS identity and the optional peer plane. It is read once and closed;
//!   nothing is unlinked. Delivery after exec matters: exec resets
//!   dumpability, so a memfd inherited across exec would sit, readable through
//!   `/proc/PID/fd` by the same user, until the runtime hardened itself.
//!   The socket then stays open: the launcher relays the scheduler's signals
//!   over it, one byte each, for the boundary to deliver to the workload
//!   (scheduler signal mode; see `boundary_server`).
//! - `--control-listener-fd M`: a listening Unix stream socket that the agent
//!   bound in a host directory the workload cannot reach. The boundary accepts
//!   supervisor connections on it instead of binding the configured path, so
//!   recovery and credential rotation can still open new connections.
//!
//! The entry has two steps, around the runtime's process qualification:
//!
//! 1. [`take_descriptors`] runs first, before any thread or child process
//!    starts: harden the process (not dumpable, no core dumps), check that
//!    `/proc` is procfs (the probes re-execute `/proc/self/exe`), then own and
//!    check both descriptors. No secret has been received yet.
//! 2. [`LaunchDescriptors::adopt`] runs after the process qualification and
//!    before the probes that need the peer plane: it receives the bundle and
//!    reads its secrets. The task-memory probe forks a child that makes
//!    itself dumpable without exec, so it must run while this process holds
//!    no secret, as upstream's path mode does by qualifying before it reads
//!    the bootstrap.

use std::fs::File;
use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd, RawFd};
use std::os::unix::fs::FileExt as _;
use std::sync::Mutex;

use openshell_sandbox_backend::boundary_protocol::{BoundaryConfig, BoundaryListener};
use serde::Deserialize;

const BUNDLE_VERSION: u32 = 1;
const MAX_BUNDLE: u64 = 1 << 20;
/// The agent seals the bundle before sending it, so no process that shares
/// the descriptor can change it after the agent wrote it.
const REQUIRED_SEALS: libc::c_int =
    libc::F_SEAL_SEAL | libc::F_SEAL_SHRINK | libc::F_SEAL_GROW | libc::F_SEAL_WRITE;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LaunchBundle {
    version: u32,
    boundary: BoundaryConfig,
    tls_certificate_chain_pem: String,
    tls_private_key_pem: String,
    /// The peer-plane file's exact bytes, as text.
    #[serde(default)]
    peer_plane: Option<String>,
}

/// What the boundary takes from the bundle once: its TLS identity, the
/// control listener and the scheduler signal channel.
struct Inherited {
    tls: Option<(Vec<u8>, Vec<u8>)>,
    listener: Option<OwnedFd>,
    signals: Option<OwnedFd>,
}

static INHERITED: Mutex<Option<Inherited>> = Mutex::new(None);

/// The boundary configuration and peer plane from an adopted bundle.
pub struct Adopted {
    pub boundary: BoundaryConfig,
    pub peer_plane: Option<Vec<u8>>,
}

/// The bootstrap channel and control listener, owned and checked, before the
/// bundle has been received.
pub struct LaunchDescriptors {
    channel: OwnedFd,
    listener: OwnedFd,
}

/// Harden this process, then take ownership of the two descriptors named on
/// the command line and check them. Reads no secret: the bundle stays queued
/// on the channel until [`LaunchDescriptors::adopt`].
///
/// # Errors
///
/// Fails when hardening fails, `/proc` is not procfs, or either descriptor is
/// missing or of the wrong kind.
pub fn take_descriptors(bootstrap_fd: RawFd, listener_fd: RawFd) -> Result<LaunchDescriptors, String> {
    harden_before_secrets()?;
    if bootstrap_fd == listener_fd {
        return Err("bootstrap and control listener descriptors must differ".into());
    }
    let channel = owned(bootstrap_fd, "bootstrap channel")?;
    let listener = owned(listener_fd, "control listener")?;
    check_listener(&listener)?;
    Ok(LaunchDescriptors { channel, listener })
}

impl LaunchDescriptors {
    /// Receive and read the bundle, and keep its TLS identity and the
    /// listener for the boundary. Call only after the process qualification,
    /// whose task-memory probe forks a child that becomes dumpable.
    ///
    /// # Errors
    ///
    /// Fails when the bundle does not arrive, is unsealed, oversized or
    /// invalid, or the descriptors were adopted before.
    pub fn adopt(self) -> Result<Adopted, String> {
        let bootstrap = receive_bootstrap(&self.channel)?;
        // The channel stays open for the scheduler's signals (see
        // `take_signal_channel`), read without the bootstrap's time limit.
        clear_receive_timeout(&self.channel)?;
        let bundle = read_bundle(bootstrap)?;
        if !matches!(bundle.boundary.listener, BoundaryListener::Unix { .. }) {
            return Err("an inherited control listener requires a Unix boundary listener".into());
        }
        let mut slot = INHERITED
            .lock()
            .map_err(|_| "launch descriptor state poisoned".to_string())?;
        if slot.is_some() {
            return Err("launch descriptors were already adopted".into());
        }
        *slot = Some(Inherited {
            tls: Some((
                bundle.tls_certificate_chain_pem.into_bytes(),
                bundle.tls_private_key_pem.into_bytes(),
            )),
            listener: Some(self.listener),
            signals: Some(self.channel),
        });
        Ok(Adopted {
            boundary: bundle.boundary,
            peer_plane: bundle.peer_plane.map(String::into_bytes),
        })
    }
}

/// The inherited TLS certificate chain and private key, or `None` when the
/// runtime was started with path inputs. Taken once.
pub(crate) fn take_tls() -> Result<Option<(Vec<u8>, Vec<u8>)>, String> {
    take(|inherited| inherited.tls.take(), "TLS identity")
}

/// The inherited control listener, or `None` when the runtime was started
/// with path inputs. Taken once.
pub(crate) fn take_listener() -> Result<Option<OwnedFd>, String> {
    take(|inherited| inherited.listener.take(), "control listener")
}

/// Whether this runtime adopted its inputs by descriptor, which only the
/// Slurm task wrapper does: scheduler signal mode, where the scheduler owns
/// the task's end.
pub(crate) fn scheduler_mode() -> bool {
    INHERITED.lock().is_ok_and(|slot| slot.is_some())
}

/// Put a test's own child process in scheduler mode, as a runtime that
/// adopted its launch inputs by descriptor is. The mode is process-wide and
/// is never left, so the process must be one that runs a single test.
#[cfg(test)]
pub(crate) fn enter_scheduler_mode_for_test() {
    *INHERITED.lock().expect("launch descriptor state") = Some(Inherited {
        tls: None,
        listener: None,
        signals: None,
    });
}

/// The launcher's end of the bootstrap channel, over which it relays the
/// scheduler's signals one byte each (scheduler signal mode), or `None` when
/// the runtime was started with path inputs. Taken once.
pub(crate) fn take_signal_channel() -> Result<Option<OwnedFd>, String> {
    take(|inherited| inherited.signals.take(), "scheduler signal channel")
}

fn take<T>(get: impl FnOnce(&mut Inherited) -> Option<T>, what: &str) -> Result<Option<T>, String> {
    let mut slot = INHERITED
        .lock()
        .map_err(|_| "launch descriptor state poisoned".to_string())?;
    match slot.as_mut() {
        None => Ok(None),
        Some(inherited) => get(inherited)
            .map(Some)
            .ok_or_else(|| format!("the inherited {what} was already used")),
    }
}

/// Before any secret is read: no same-UID process may read this process's
/// memory, no core dump may hold it, and `/proc` must be the kernel's procfs,
/// since the qualification probes re-execute `/proc/self/exe`. Upstream's
/// `qualify_runtime` tightens dumpability again later; that is harmless.
#[allow(unsafe_code)]
fn harden_before_secrets() -> Result<(), String> {
    // SAFETY: PR_SET_DUMPABLE takes one scalar and only tightens this process.
    if unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) } < 0 {
        return Err(format!(
            "make the runtime nondumpable: {}",
            std::io::Error::last_os_error()
        ));
    }
    let none = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: setrlimit reads one initialized struct.
    if unsafe { libc::setrlimit(libc::RLIMIT_CORE, &raw const none) } < 0 {
        return Err(format!(
            "disable runtime core dumps: {}",
            std::io::Error::last_os_error()
        ));
    }
    check_procfs("/proc")
}

/// `path` must be a procfs mount.
#[allow(unsafe_code)]
fn check_procfs(path: &str) -> Result<(), String> {
    let path_c = std::ffi::CString::new(path).map_err(|e| e.to_string())?;
    // SAFETY: statfs writes one struct of the declared type; zeroed is valid.
    let mut fs: libc::statfs = unsafe { std::mem::zeroed() };
    // SAFETY: a NUL-terminated path and a struct pointer.
    if unsafe { libc::statfs(path_c.as_ptr(), &raw mut fs) } < 0 {
        return Err(format!(
            "inspect {path}: {}",
            std::io::Error::last_os_error()
        ));
    }
    // f_type is i64 on glibc and u64 on musl.
    if u64::try_from(fs.f_type).ok() != u64::try_from(libc::PROC_SUPER_MAGIC).ok() {
        return Err(format!("{path} is not procfs; refusing to start"));
    }
    Ok(())
}

/// Own an inherited descriptor and mark it close-on-exec.
#[allow(unsafe_code)]
fn owned(fd: RawFd, what: &str) -> Result<OwnedFd, String> {
    if fd < 3 {
        return Err(format!("the {what} descriptor must not be standard I/O"));
    }
    // SAFETY: fcntl on an arbitrary integer only reports EBADF if it is not open.
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags < 0 {
        return Err(format!("the {what} descriptor {fd} is not open"));
    }
    // SAFETY: as above; the descriptor is open.
    if unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) } < 0 {
        return Err(format!(
            "mark the {what} descriptor close-on-exec: {}",
            std::io::Error::last_os_error()
        ));
    }
    // SAFETY: the descriptor is open and nothing else in this process owns it;
    // `adopt` runs once, before any other code could have used it.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// Receive the bundle's memfd from the launcher: one byte carrying exactly
/// one descriptor, within ten seconds.
#[allow(unsafe_code)]
fn receive_bootstrap(channel: &OwnedFd) -> Result<OwnedFd, String> {
    if socket_option(channel, libc::SO_DOMAIN)? != libc::AF_UNIX
        || socket_option(channel, libc::SO_TYPE)? != libc::SOCK_STREAM
        || socket_option(channel, libc::SO_ACCEPTCONN)? != 0
    {
        return Err("the bootstrap channel must be a connected Unix stream socket".into());
    }
    let timeout = libc::timeval {
        tv_sec: 10,
        tv_usec: 0,
    };
    // SAFETY: SO_RCVTIMEO reads one initialized timeval.
    unsafe {
        libc::setsockopt(
            channel.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&raw const timeout).cast(),
            libc::socklen_t::try_from(size_of::<libc::timeval>()).map_err(|e| e.to_string())?,
        )
    };
    let mut byte = [0_u8; 1];
    let mut io = libc::iovec {
        iov_base: byte.as_mut_ptr().cast(),
        iov_len: 1,
    };
    // Room for two descriptors, so an extra one is seen and refused.
    let mut control = [0_u64; 8];
    // SAFETY: zeroed msghdr is valid; the fields below point at live buffers.
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &raw mut io;
    message.msg_iovlen = 1;
    message.msg_control = control.as_mut_ptr().cast();
    // size_t on glibc, socklen_t on musl.
    message.msg_controllen = size_of_val(&control)
        .try_into()
        .map_err(|_| "control buffer size".to_string())?;
    // SAFETY: recvmsg fills the buffers described by `message`.
    let received =
        unsafe { libc::recvmsg(channel.as_raw_fd(), &raw mut message, libc::MSG_CMSG_CLOEXEC) };
    if received != 1 {
        return Err(format!(
            "no bootstrap from the launcher: {}",
            std::io::Error::last_os_error()
        ));
    }
    let mut fds = Vec::new();
    // SAFETY: CMSG_* walk the control buffer recvmsg filled.
    unsafe {
        let mut header = libc::CMSG_FIRSTHDR(&raw const message);
        while !header.is_null() {
            if (*header).cmsg_level == libc::SOL_SOCKET && (*header).cmsg_type == libc::SCM_RIGHTS {
                let data = libc::CMSG_DATA(header).cast::<RawFd>();
                // cmsg_len is size_t on glibc and socklen_t on musl.
                let length = usize::try_from((*header).cmsg_len).unwrap_or(0);
                let count = length.saturating_sub(libc::CMSG_LEN(0) as usize) / size_of::<RawFd>();
                for i in 0..count {
                    fds.push(OwnedFd::from_raw_fd(data.add(i).read_unaligned()));
                }
            }
            header = libc::CMSG_NXTHDR(&raw const message, header);
        }
    }
    if message.msg_flags & libc::MSG_CTRUNC != 0 || fds.len() != 1 {
        return Err("the launcher must send exactly one bootstrap descriptor".into());
    }
    Ok(fds.remove(0))
}

#[allow(unsafe_code)]
fn clear_receive_timeout(channel: &OwnedFd) -> Result<(), String> {
    let none = libc::timeval {
        tv_sec: 0,
        tv_usec: 0,
    };
    // SAFETY: SO_RCVTIMEO reads one initialized timeval.
    let result = unsafe {
        libc::setsockopt(
            channel.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&raw const none).cast(),
            libc::socklen_t::try_from(size_of::<libc::timeval>()).map_err(|e| e.to_string())?,
        )
    };
    if result < 0 {
        return Err(format!(
            "clear the bootstrap channel's receive timeout: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

#[allow(unsafe_code)]
fn socket_option(fd: &OwnedFd, name: libc::c_int) -> Result<libc::c_int, String> {
    let mut value: libc::c_int = 0;
    let mut length =
        libc::socklen_t::try_from(size_of::<libc::c_int>()).map_err(|e| e.to_string())?;
    // SAFETY: an int-sized option read into an int.
    let result = unsafe {
        libc::getsockopt(
            fd.as_raw_fd(),
            libc::SOL_SOCKET,
            name,
            (&raw mut value).cast(),
            &raw mut length,
        )
    };
    if result < 0 {
        return Err(format!(
            "the descriptor is not a socket: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(value)
}

#[allow(unsafe_code)]
fn read_bundle(fd: OwnedFd) -> Result<LaunchBundle, String> {
    // SAFETY: F_GET_SEALS on an owned descriptor.
    let seals = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GET_SEALS) };
    if seals < 0 || seals & REQUIRED_SEALS != REQUIRED_SEALS {
        return Err("the bootstrap descriptor must be a sealed memfd".into());
    }
    let file = File::from(fd);
    let metadata = file
        .metadata()
        .map_err(|e| format!("inspect bootstrap: {e}"))?;
    if !metadata.is_file() || metadata.len() == 0 || metadata.len() > MAX_BUNDLE {
        return Err("the bootstrap bundle is empty, oversized or not a file".into());
    }
    let mut bytes = vec![0; usize::try_from(metadata.len()).map_err(|e| e.to_string())?];
    // From offset 0: the agent's write left the shared file offset at the end.
    file.read_exact_at(&mut bytes, 0)
        .map_err(|e| format!("read bootstrap: {e}"))?;
    drop(file);
    let bundle: LaunchBundle =
        serde_json::from_slice(&bytes).map_err(|e| format!("decode bootstrap bundle: {e}"))?;
    if bundle.version != BUNDLE_VERSION {
        return Err(format!(
            "unsupported bootstrap bundle version {}",
            bundle.version
        ));
    }
    Ok(bundle)
}

fn check_listener(fd: &OwnedFd) -> Result<(), String> {
    if socket_option(fd, libc::SO_DOMAIN)? != libc::AF_UNIX
        || socket_option(fd, libc::SO_TYPE)? != libc::SOCK_STREAM
        || socket_option(fd, libc::SO_ACCEPTCONN)? != 1
    {
        return Err("the control listener must be a listening Unix stream socket".into());
    }
    Ok(())
}

#[cfg(test)]
#[allow(unsafe_code)]
mod tests {
    use super::*;
    use std::io::Write as _;

    fn memfd(bytes: &[u8], seals: libc::c_int) -> OwnedFd {
        // SAFETY: memfd_create with a static name; the result is checked.
        let fd = unsafe {
            libc::memfd_create(
                c"bundle".as_ptr(),
                libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING,
            )
        };
        assert!(fd >= 0);
        // SAFETY: a new descriptor owned here.
        let mut file = unsafe { File::from_raw_fd(fd) };
        file.write_all(bytes).unwrap();
        if seals != 0 {
            // SAFETY: F_ADD_SEALS on an owned memfd.
            assert_eq!(unsafe { libc::fcntl(fd, libc::F_ADD_SEALS, seals) }, 0);
        }
        file.into()
    }

    #[test]
    fn refuses_an_unsealed_bundle() {
        let error = read_bundle(memfd(b"{}", 0)).err().unwrap();
        assert!(error.contains("sealed memfd"), "{error}");
    }

    #[test]
    fn refuses_unknown_fields_and_versions() {
        let error = read_bundle(memfd(br#"{"version":1,"extra":1}"#, REQUIRED_SEALS))
            .err()
            .unwrap();
        assert!(error.contains("decode bootstrap bundle"), "{error}");
    }

    #[test]
    fn listener_must_be_listening_unix_stream() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("control.sock");
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        assert!(check_listener(&OwnedFd::from(listener)).is_ok());
        let (left, _right) = std::os::unix::net::UnixStream::pair().unwrap();
        assert!(check_listener(&OwnedFd::from(left)).is_err());
        let not_socket = memfd(b"x", 0);
        assert!(check_listener(&not_socket).is_err());
    }

    #[test]
    fn standard_io_is_never_adopted() {
        assert!(owned(1, "test").is_err());
    }

    #[allow(unsafe_code)]
    fn send_fds(socket: &std::os::unix::net::UnixStream, fds: &[RawFd]) {
        let mut byte = [b'b'];
        let mut io = libc::iovec {
            iov_base: byte.as_mut_ptr().cast(),
            iov_len: 1,
        };
        let mut control = [0_u64; 8];
        // SAFETY: as in receive_bootstrap, with one SCM_RIGHTS header filled in.
        unsafe {
            let mut message: libc::msghdr = std::mem::zeroed();
            message.msg_iov = &raw mut io;
            message.msg_iovlen = 1;
            message.msg_control = control.as_mut_ptr().cast();
            let space = libc::CMSG_SPACE(u32::try_from(size_of_val(fds)).unwrap());
            message.msg_controllen = space.try_into().unwrap();
            let header = libc::CMSG_FIRSTHDR(&raw const message);
            (*header).cmsg_level = libc::SOL_SOCKET;
            (*header).cmsg_type = libc::SCM_RIGHTS;
            (*header).cmsg_len = libc::CMSG_LEN(u32::try_from(size_of_val(fds)).unwrap())
                .try_into()
                .unwrap();
            std::ptr::copy_nonoverlapping(fds.as_ptr(), libc::CMSG_DATA(header).cast(), fds.len());
            assert_eq!(libc::sendmsg(socket.as_raw_fd(), &raw const message, 0), 1);
        }
    }

    #[test]
    fn receives_exactly_one_bootstrap_descriptor() {
        let bundle = memfd(b"{}", REQUIRED_SEALS);
        let (launcher, runtime) = std::os::unix::net::UnixStream::pair().unwrap();
        send_fds(&launcher, &[bundle.as_raw_fd()]);
        let received = receive_bootstrap(&OwnedFd::from(runtime)).unwrap();
        assert_eq!(
            File::from(received).metadata().unwrap().len(),
            2,
            "the received descriptor is the bundle"
        );
        let (launcher, runtime) = std::os::unix::net::UnixStream::pair().unwrap();
        send_fds(&launcher, &[bundle.as_raw_fd(), bundle.as_raw_fd()]);
        assert!(receive_bootstrap(&OwnedFd::from(runtime)).is_err());
        let (launcher, runtime) = std::os::unix::net::UnixStream::pair().unwrap();
        drop(launcher);
        assert!(receive_bootstrap(&OwnedFd::from(runtime)).is_err());
    }

    #[test]
    fn only_procfs_passes_the_procfs_check() {
        assert!(check_procfs("/proc").is_ok());
        let error = check_procfs("/").err().unwrap();
        assert!(error.contains("not procfs"), "{error}");
    }
}
