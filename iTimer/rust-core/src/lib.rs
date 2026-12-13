//! C FFI shim over the `idevice` crate for iTimer.
//!
//! Two capabilities, both new in this module:
//!
//! 1. **iOS 27 self-pairing** — the phone pairs with iTimer itself:
//!    `it_pair_host_prepare` generates the host identity (Ed25519 key pair +
//!    `altIRK`) and the Bonjour TXT records; Swift owns the listener, the
//!    NetService advertisement and the PIN surface; `it_pair_host_accept_fd`
//!    runs the SRP pair-setup against the already-connected socket and hands
//!    back the RP pairing file to persist. Modeled on SideInstaller's
//!    pairing.rs (SideInstaller by FrizzleM — see ACKNOWLEDGEMENTS.md).
//!
//! 2. **Clock pushes over the RSD tunnel** — `it_push_time` dials the phone's
//!    own `remotepairingdeviced` listener, pair-verifies with the stored RP
//!    record, opens the TLS-PSK tunnel, connects to
//!    `com.apple.mobile.lockdown.remote.trusted` and issues
//!    `SetValue TimeIntervalSince1970` (+ optional `TimeZone`), mirroring
//!    iTimer's classic LockdownClient semantics.
//!
//! Conventions: every fallible call returns `*mut ITFFIError` (NULL on
//! success, freed with `it_error_free`). Handles are opaque boxes freed by
//! their own `*_free`. All blocking work runs on a shared tokio runtime so
//! calls are safe from any thread, including Swift `Task.detached`.

use std::ffi::{CStr, CString, c_char, c_void};
use std::net::SocketAddr;
use std::ptr::null_mut;

use idevice::remote_pairing::{
    PairableHost, PairableHostInfo, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
use idevice::services::lockdown::LockdownClient;
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, RsdService};

// ---------------------------------------------------------------------------
// Error type
// ---------------------------------------------------------------------------

/// Mirrors idevice-ffi's IdeviceFfiError: numeric codes plus a message the
/// caller must free with `it_error_free`.
#[repr(C)]
pub struct ITFFIError {
    pub code: i32,
    pub sub_code: i32,
    pub message: *const c_char,
}

fn ffi_err(err: IdeviceError) -> *mut ITFFIError {
    let code = err.code();
    let sub_code = err.sub_code();
    let msg = CString::new(format!("{:?}", err))
        .unwrap_or_else(|_| CString::new("invalid error").unwrap());
    Box::into_raw(Box::new(ITFFIError {
        code,
        sub_code,
        message: msg.into_raw(),
    }))
}

/// Frees an error from any call in this library.
///
/// # Safety
/// `err` must be an error allocated by this library, or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_error_free(err: *mut ITFFIError) {
    if err.is_null() {
        return;
    }
    unsafe {
        let _ = CString::from_raw((*err).message as *mut c_char);
        let _ = Box::from_raw(err);
    }
}

/// Frees a C string returned by this library (service ids, device fields).
///
/// # Safety
/// `ptr` must come from a `*mut c_char` out-parameter of this library, or be
/// NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe { let _ = CString::from_raw(ptr); }
    }
}

/// Frees a byte buffer returned by this library (TXT blobs, serialized
/// RP files).
///
/// # Safety
/// `ptr` must come from a `*mut u8` out-parameter of this library, or be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_data_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() {
        unsafe { let _ = Vec::from_raw_parts(ptr, len, len); }
    }
}

// ---------------------------------------------------------------------------
// Shared tokio runtime
// ---------------------------------------------------------------------------

/// One multi-thread runtime for the whole process. First use lazily starts it.
fn block_on<F: std::future::Future>(fut: F) -> Result<F::Output, IdeviceError> {
    use std::sync::OnceLock;
    use tokio::runtime::Runtime;
    static RT: OnceLock<Runtime> = OnceLock::new();
    let rt = RT.get_or_init(|| {
        Runtime::new().unwrap_or_else(|e| panic!("itimer_ffi: tokio runtime init failed: {e}"))
    });
    Ok(rt.block_on(fut))
}

// ---------------------------------------------------------------------------
// RP pairing file persistence
// ---------------------------------------------------------------------------

/// Opaque handle around an `RpPairingFile`.
pub struct ITRpPairingFile(pub RpPairingFile);

/// Generates a fresh host identity (Ed25519 key pair + identifier) for a new
/// pairing. Store the result; `it_pair_host_prepare` accepts a stored file to
/// reuse the identity so a re-pair keeps every record the device already holds.
///
/// # Safety
/// `sending_host` must be a valid NUL-terminated string; `out` non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_rp_file_generate(
    sending_host: *const c_char,
    out: *mut *mut ITRpPairingFile,
) -> *mut ITFFIError {
    if sending_host.is_null() || out.is_null() {
        return ffi_err(IdeviceError::FfiInvalidArg);
    }
    let host = match unsafe { CStr::from_ptr(sending_host) }.to_str() {
        Ok(h) => h.to_string(),
        Err(_) => return ffi_err(IdeviceError::FfiInvalidString),
    };
    let file = RpPairingFile::generate(host);
    unsafe { *out = Box::into_raw(Box::new(ITRpPairingFile(file))) };
    null_mut()
}

/// Parses an RP pairing file from plist bytes (XML or binary), as stored by
/// `it_rp_file_write`.
///
/// # Safety
/// `data` must point to `len` valid bytes; `out` non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_rp_file_read(
    data: *const u8,
    len: usize,
    out: *mut *mut ITRpPairingFile,
) -> *mut ITFFIError {
    if data.is_null() || out.is_null() {
        return ffi_err(IdeviceError::FfiInvalidArg);
    }
    let bytes = unsafe { std::slice::from_raw_parts(data, len) };
    match RpPairingFile::from_bytes(bytes) {
        Ok(f) => {
            unsafe { *out = Box::into_raw(Box::new(ITRpPairingFile(f))) };
            null_mut()
        }
        Err(e) => ffi_err(e),
    }
}

/// Serializes the file to XML plist bytes. Free `out_data` with
/// `it_data_free(out_data, *out_len)` — the buffer is one allocation whose
/// length `it_data_free` needs.
///
/// # Safety
/// `handle` from this library; `out_data`/`out_len` non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_rp_file_write(
    handle: *const ITRpPairingFile,
    out_data: *mut *mut u8,
    out_len: *mut usize,
) -> *mut ITFFIError {
    if handle.is_null() || out_data.is_null() || out_len.is_null() {
        return ffi_err(IdeviceError::FfiInvalidArg);
    }
    let bytes = unsafe { (*handle).0.to_bytes() };
    // Hand out an exact-capacity allocation (boxed slice) so it_data_free's
    // Vec::from_raw_parts(ptr, len, len) reconstructs it validly.
    let bytes = bytes.into_boxed_slice();
    let len = bytes.len();
    let ptr = Box::into_raw(Box::from(bytes)) as *mut u8;
    unsafe {
        *out_data = ptr;
        *out_len = len;
    }
    null_mut()
}

/// The Bonjour service instance name (a UUID derived from the host name on
/// first generate; stable across saves because it lives in the file).
///
/// # Safety
/// `handle` from this library; `out` non-null; free the string with
/// `it_string_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_rp_file_identifier(
    handle: *const ITRpPairingFile,
    out: *mut *mut c_char,
) -> *mut ITFFIError {
    if handle.is_null() || out.is_null() {
        return ffi_err(IdeviceError::FfiInvalidArg);
    }
    let id = unsafe { (*handle).0.identifier().to_string() };
    match CString::new(id) {
        Ok(s) => {
            unsafe { *out = s.into_raw() };
            null_mut()
        }
        Err(_) => ffi_err(IdeviceError::FfiInvalidString),
    }
}

/// Frees a pairing-file handle.
///
/// # Safety
/// `handle` from this library, or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_rp_file_free(handle: *mut ITRpPairingFile) {
    if !handle.is_null() {
        unsafe { let _ = Box::from_raw(handle); }
    }
}

// ---------------------------------------------------------------------------
// Self-pairing host (iOS 27)
// ---------------------------------------------------------------------------

/// Opaque handle holding the host identity between prepare and accept.
pub struct ITPairableHost {
    pairing_file: RpPairingFile,
    host_info: PairableHostInfo,
}

/// Called with the 6-digit setup PIN when the device reaches the PIN stage.
pub type ITPinCallback = Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>;

/// Outcome payload copied to the caller after a successful accept.
#[repr(C)]
pub struct ITPairedDevice {
    pub name: *mut c_char,
    pub model: *mut c_char,
    pub udid: *mut c_char,
}

/// Prepares a pairing host:
/// - reuses `pairing_file`'s Ed25519 identity when given (so re-pairing keeps
///   every record already minted from it), else generates one;
/// - reuses `alt_irk` (16 bytes) when given, else generates one and returns
///   it through `out_host_alt_irk` — persist it next to the pairing file; the
///   Bonjour `authTag` is derived from it, so an already-paired device can
///   recognize this host on a later run;
/// - returns the Bonjour service instance name (`out_service_id`, free with
///   `it_string_free`) and the TXT records as a plist dict XML blob
///   (`out_txt_data`/`out_txt_len`, free with `it_data_free`).
///
/// The caller then: publishes `_remotepairing-pairable-host._tcp` with these
/// TXT records, listens on any TCP port, and calls `it_pair_host_accept_fd`
/// with the accepted socket fd.
///
/// # Safety
/// `name` NUL-terminated; out-pointers non-null; `alt_irk` NULL or 16 bytes;
/// `out_host_alt_irk` NULL or 16 writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_pair_host_prepare(
    name: *const c_char,
    pairing_file: *mut ITRpPairingFile,
    alt_irk: *const u8,
    out_handle: *mut *mut ITPairableHost,
    out_service_id: *mut *mut c_char,
    out_txt_data: *mut *mut u8,
    out_txt_len: *mut usize,
    out_host_alt_irk: *mut u8,
) -> *mut ITFFIError {
    if name.is_null() || out_handle.is_null() || out_service_id.is_null()
        || out_txt_data.is_null() || out_txt_len.is_null() {
        return ffi_err(IdeviceError::FfiInvalidArg);
    }
    let name = match unsafe { CStr::from_ptr(name) }.to_str() {
        Ok(s) => s.to_string(),
        Err(_) => return ffi_err(IdeviceError::FfiInvalidString),
    };

    // Reuse the stored identity when the caller passes one; a fresh identity
    // would invalidate every pairing record already on the device.
    let mut pairing_file = if pairing_file.is_null() {
        RpPairingFile::generate(&name)
    } else {
        unsafe { (*pairing_file).0.clone() }
    };
    // A previous device's altIRK must not leak into a new pairing.
    pairing_file.alt_irk = None;

    let mut host_info = PairableHostInfo::generate(&name, "Mac17,7");
    if !alt_irk.is_null() {
        unsafe { host_info.alt_irk.copy_from_slice(std::slice::from_raw_parts(alt_irk, 16)) };
    }

    let service_id = pairing_file.identifier.clone();
    // TXT records as an XML plist dict — trivially parseable from Swift and
    // matches what idevice-ffi's pairable_host_prepare returns.
    let mut dict = plist::Dictionary::new();
    for (k, v) in host_info.mdns_txt_records(&service_id) {
        dict.insert(k, plist::Value::String(v));
    }
    let mut txt = Vec::new();
    if let Err(e) = plist::to_writer_xml(&mut txt, &plist::Value::Dictionary(dict)) {
        return ffi_err(IdeviceError::InternalError(format!("TXT encode: {e}")));
    }

    let service_id_c = match CString::new(service_id) {
        Ok(s) => s,
        Err(_) => return ffi_err(IdeviceError::FfiInvalidString),
    };

    let handle = Box::new(ITPairableHost {
        pairing_file,
        host_info,
    });
    // Exact-capacity allocation, same contract as it_rp_file_write.
    let txt = txt.into_boxed_slice();
    let len = txt.len();
    let ptr = Box::into_raw(Box::from(txt)) as *mut u8;

    unsafe {
        if !out_host_alt_irk.is_null() {
            std::ptr::copy_nonoverlapping(handle.host_info.alt_irk.as_ptr(), out_host_alt_irk, 16);
        }
        *out_handle = Box::into_raw(handle);
        *out_service_id = service_id_c.into_raw();
        *out_txt_data = ptr;
        *out_txt_len = len;
    }
    null_mut()
}

/// Wrapper so the PIN callback context can cross the async boundary; the
/// caller keeps it valid until this call returns.
struct PinCtx(*mut c_void);
unsafe impl Send for PinCtx {}

/// Runs the SRP pair-setup against a device that already connected to `fd`
/// (the socket the caller accepted from its listener). Blocks until pairing
/// succeeds or fails; the fd is duplicated, the caller keeps ownership.
///
/// On success: `pairing_file_out` receives the updated file (caller persists
/// it and frees the handle), `out_peer` receives device name/model/udid
/// strings (free each with `it_string_free`), and `pin_cb` was invoked at
/// least once with the setup PIN.
///
/// # Safety
/// `handle` from `it_pair_host_prepare`; `fd` a connected TCP socket;
/// `pin_cb`/`ctx` valid until return; out-pointers non-null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_pair_host_accept_fd(
    handle: *mut ITPairableHost,
    fd: i32,
    pin_cb: ITPinCallback,
    ctx: *mut c_void,
    out_peer: *mut ITPairedDevice,
    pairing_file_out: *mut *mut ITRpPairingFile,
) -> *mut ITFFIError {
    if handle.is_null() || pairing_file_out.is_null() || fd < 0 {
        return ffi_err(IdeviceError::FfiInvalidArg);
    }

    let handle = unsafe { &*handle };
    let host_info = handle.host_info.clone();
    let mut pairing_file = handle.pairing_file.clone();
    let pin_ctx = PinCtx(ctx);

    let res = block_on(async move {
        let dup_fd = unsafe { libc::dup(fd) };
        if dup_fd < 0 {
            return Err(IdeviceError::Socket(std::io::Error::last_os_error()));
        }
        // PairableHost::accept wants a non-blocking tokio stream.
        let std_stream = unsafe { std::net::TcpStream::from_raw_fd(dup_fd) };
        std_stream
            .set_nonblocking(true)
            .map_err(IdeviceError::Socket)?;
        let stream = tokio::net::TcpStream::from_std(std_stream).map_err(IdeviceError::Socket)?;

        let socket = RpPairingSocket::new_device(stream);
        let mut host = PairableHost::new(socket, host_info);
        let peer = host
            .accept(&mut pairing_file, move |pin| {
                if let (Some(cb), Ok(pin)) = (pin_cb, CString::new(pin)) {
                    cb(pin.as_ptr(), pin_ctx.0);
                }
                std::future::ready(())
            })
            .await?;
        Ok::<_, IdeviceError>((pairing_file, peer))
    });

    match res {
        Ok((file, peer)) => {
            unsafe {
                if !out_peer.is_null() {
                    *out_peer = ITPairedDevice {
                        name: CString::new(peer.name.clone()).unwrap_or_default().into_raw(),
                        model: CString::new(peer.model.clone()).unwrap_or_default().into_raw(),
                        udid: CString::new(peer.remotepairing_udid.clone())
                            .unwrap_or_default()
                            .into_raw(),
                    };
                }
                *pairing_file_out = Box::into_raw(Box::new(ITRpPairingFile(file)));
            }
            null_mut()
        }
        Err(e) => ffi_err(e),
    }
}

/// Frees a pairing-host handle (without stopping pairing — accept blocks on
/// its own thread and returns by itself).
///
/// # Safety
/// `handle` from `it_pair_host_prepare`, or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_pair_host_free(handle: *mut ITPairableHost) {
    if !handle.is_null() {
        unsafe { let _ = Box::from_raw(handle); }
    }
}

// ---------------------------------------------------------------------------
// Clock push over the RSD TLS-PSK tunnel
// ---------------------------------------------------------------------------

/// One-shot push: dial `ip:port` (the phone's remotepairingdeviced listener,
/// usually 49152), pair-verify with `pairing_file`, open the TLS-PSK tunnel,
/// connect to `com.apple.mobile.lockdown.remote.trusted`, then
/// `SetValue TimeIntervalSince1970 = epoch` (+ `SetValue TimeZone` when
/// `tz` is non-NULL). Returns NULL on success, an error otherwise.
///
/// Mirrors iTimer's classic LockdownClient flight: same key, same optional
/// time-zone push, one blocking call from a detached task.
///
/// # Safety
/// `ip` NUL-terminated dotted-quad; `pairing_file` from this library;
/// `tz` NULL or NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn it_push_time(
    ip: *const c_char,
    port: u16,
    pairing_file: *mut ITRpPairingFile,
    epoch: f64,
    tz: *const c_char,
) -> *mut ITFFIError {
    if ip.is_null() || pairing_file.is_null() {
        return ffi_err(IdeviceError::FfiInvalidArg);
    }
    let ip_str = match unsafe { CStr::from_ptr(ip) }.to_str() {
        Ok(s) => s.to_string(),
        Err(_) => return ffi_err(IdeviceError::FfiInvalidString),
    };
    let addr: SocketAddr = match format!("{ip_str}:{port}").parse() {
        Ok(a) => a,
        Err(_) => return ffi_err(IdeviceError::FfiInvalidArg),
    };
    let tz = if tz.is_null() {
        None
    } else {
        match unsafe { CStr::from_ptr(tz) }.to_str() {
            Ok(s) => Some(s.to_string()),
            Err(_) => return ffi_err(IdeviceError::FfiInvalidString),
        }
    };
    // Borrowed for the flight; the caller keeps ownership of the handle.
    let pairing_file = unsafe { &mut (*pairing_file).0 };

    let res = block_on(async move {
        // 1. Dial the device's remote-pairing listener and pair-verify.
        let stream = tokio::net::TcpStream::connect(addr)
            .await
            .map_err(|e| IdeviceError::InternalError(format!("connect: {e}")))?;
        let conn = RpPairingSocket::new(stream);
        let mut rpc = RemotePairingClient::new(conn, "iTimer");
        rpc.connect(pairing_file, || async { "000000".to_string() }).await?;

        // 2. Ask the device to open a tunnel listener, then dial it back and
        //    complete the TLS-PSK handshake with the pairing session key.
        let tunnel_port = rpc.create_tcp_listener().await?;
        let mut tunnel_addr = addr;
        tunnel_addr.set_port(tunnel_port);
        let tunnel_stream = tokio::net::TcpStream::connect(tunnel_addr)
            .await
            .map_err(|e| IdeviceError::InternalError(format!("tunnel connect: {e}")))?;
        let tunnel = idevice::remote_pairing::connect_tls_psk_tunnel_native(
            tunnel_stream,
            rpc.encryption_key(),
        )
        .await?;

        let client_ip: std::net::IpAddr = tunnel
            .info
            .client_address
            .parse()
            .map_err(|e| IdeviceError::InternalError(format!("client ip: {e}")))?;
        let server_ip: std::net::IpAddr = tunnel
            .info
            .server_address
            .parse()
            .map_err(|e| IdeviceError::InternalError(format!("server ip: {e}")))?;
        let mtu = tunnel.info.mtu as usize;
        let rsd_port = tunnel.info.server_rsd_port;

        // 3. Drive the in-process TCP stack over the tunnel and run the RSD
        //    handshake on the device's remote service-discovery port.
        let raw = tunnel.into_inner();
        let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(raw), client_ip, server_ip);
        adapter.set_mss(mtu.min(8192) - 60);
        let mut adapter: AdapterHandle = adapter.to_async_handle();
        let rsd_stream = adapter
            .connect(rsd_port)
            .await
            .map_err(|e| IdeviceError::InternalError(format!("rsd connect: {e}")))?;
        let mut handshake = RsdHandshake::new(rsd_stream).await?;

        // 4. lockdownd over RSD: check in, then SetValue the clock.
        let mut lockdown = <LockdownClient as RsdService>::connect_rsd(&mut adapter, &mut handshake)
            .await?;

        lockdown
            .set_value(
                "TimeIntervalSince1970",
                plist::Value::Real(epoch),
                None,
            )
            .await?;
        if let Some(tz) = tz {
            lockdown
                .set_value("TimeZone", plist::Value::String(tz), None)
                .await?;
        }
        Ok::<_, IdeviceError>(())
    });

    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err(e),
    }
}
