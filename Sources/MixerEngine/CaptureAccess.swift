import Darwin
import Foundation
import MixerKit

/// Core Audio has no tri-state consent query. Resolve only the audio-capture TCC SPI and
/// fail closed if the framework changes. No screen-recording or microphone permission is used.
enum CaptureAccess {
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Completion = @convention(block) (Bool) -> Void
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping Completion) -> Void
    private static var service: CFString { "kTCCServiceAudioCapture" as CFString }
    private static let functions: (Preflight?, Request?) = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LOCAL | RTLD_LAZY)
        else { return (nil, nil) }
        return (dlsym(handle, "TCCAccessPreflight").map { unsafeBitCast($0, to: Preflight.self) },
                dlsym(handle, "TCCAccessRequest").map { unsafeBitCast($0, to: Request.self) })
    }()

    static var current: CapturePermission {
        switch functions.0?(service, nil) {
        case 0: .granted
        case 2: .undetermined
        default: .denied
        }
    }

    static func request(_ finished: @escaping @Sendable () -> Void) {
        guard current == .undetermined, let request = functions.1 else { finished(); return }
        request(service, nil) { _ in finished() }
    }
}
