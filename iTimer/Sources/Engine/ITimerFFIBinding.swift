import Foundation

/// Swift-side bindings for the Rust core (rust-core/src/lib.rs).
///
/// The symbols live in ITimerFFI.xcframework's static library; this shim
/// declares them directly (equivalent to the C header
/// rust-core/include/itimer_ffi.h) so no Clang module is required for the
/// Swift target to see them. Struct layouts below mirror the #[repr(C)]
/// definitions exactly; handle types are opaque and never dereferenced
/// from Swift.

// MARK: - C types (layout-identical to the Rust #[repr(C)] structs)

/// Mirrors ITFFIError: two i32s and a const char* (16 bytes on arm64).
struct ITFFIError {
    var code: Int32
    var sub_code: Int32
    var message: UnsafePointer<CChar>?
}

/// Opaque handle types — never dereferenced from Swift.
struct ITRpPairingFile {}
struct ITPairableHost {}

/// Mirrors ITPairedDevice: three owned char* fields, freed with it_string_free.
struct ITPairedDevice {
    var name: UnsafeMutablePointer<CChar>?
    var model: UnsafeMutablePointer<CChar>?
    var udid: UnsafeMutablePointer<CChar>?
}

/// The PIN callback handed to it_pair_host_accept_fd.
typealias ITPinCallback = @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void

// MARK: - FFI functions

@_silgen_name("it_error_free")
func it_error_free(_ err: UnsafeMutablePointer<ITFFIError>?)

@_silgen_name("it_string_free")
func it_string_free(_ ptr: UnsafeMutablePointer<CChar>?)

@_silgen_name("it_data_free")
func it_data_free(_ ptr: UnsafeMutablePointer<UInt8>?, _ len: Int)

@_silgen_name("it_rp_file_generate")
func it_rp_file_generate(_ sendingHost: UnsafePointer<CChar>?,
                        _ out: UnsafeMutablePointer<UnsafeMutablePointer<ITRpPairingFile>?>?) -> UnsafeMutablePointer<ITFFIError>?

@_silgen_name("it_rp_file_read")
func it_rp_file_read(_ data: UnsafePointer<UInt8>?, _ len: Int,
                     _ out: UnsafeMutablePointer<UnsafeMutablePointer<ITRpPairingFile>?>?) -> UnsafeMutablePointer<ITFFIError>?

@_silgen_name("it_rp_file_write")
func it_rp_file_write(_ handle: UnsafeMutablePointer<ITRpPairingFile>?,
                      _ outData: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
                      _ outLen: UnsafeMutablePointer<Int>?) -> UnsafeMutablePointer<ITFFIError>?

@_silgen_name("it_rp_file_identifier")
func it_rp_file_identifier(_ handle: UnsafeMutablePointer<ITRpPairingFile>?,
                           _ out: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> UnsafeMutablePointer<ITFFIError>?

@_silgen_name("it_rp_file_free")
func it_rp_file_free(_ handle: UnsafeMutablePointer<ITRpPairingFile>?)

@_silgen_name("it_pair_host_prepare")
func it_pair_host_prepare(_ name: UnsafePointer<CChar>?,
                          _ pairingFile: UnsafeMutablePointer<ITRpPairingFile>?,
                          _ altIrk: UnsafePointer<UInt8>?,
                          _ outHandle: UnsafeMutablePointer<UnsafeMutablePointer<ITPairableHost>?>?,
                          _ outServiceId: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                          _ outTxtData: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
                          _ outTxtLen: UnsafeMutablePointer<Int>?,
                          _ outHostAltIrk: UnsafeMutablePointer<UInt8>?) -> UnsafeMutablePointer<ITFFIError>?

@_silgen_name("it_pair_host_accept_fd")
func it_pair_host_accept_fd(_ handle: UnsafeMutablePointer<ITPairableHost>?,
                            _ fd: Int32,
                            _ pinCb: ITPinCallback?,
                            _ context: UnsafeMutableRawPointer?,
                            _ outPeer: UnsafeMutablePointer<ITPairedDevice>?,
                            _ pairingFileOut: UnsafeMutablePointer<UnsafeMutablePointer<ITRpPairingFile>?>?) -> UnsafeMutablePointer<ITFFIError>?

@_silgen_name("it_pair_host_free")
func it_pair_host_free(_ handle: UnsafeMutablePointer<ITPairableHost>?)

@_silgen_name("it_push_time")
func it_push_time(_ ip: UnsafePointer<CChar>?,
                  _ port: UInt16,
                  _ pairingFile: UnsafeMutablePointer<ITRpPairingFile>?,
                  _ epoch: Double,
                  _ tz: UnsafePointer<CChar>?) -> UnsafeMutablePointer<ITFFIError>?
