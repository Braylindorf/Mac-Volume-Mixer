import AppKit
import AudioToolbox
import MixerKit

struct AppIdentity: Hashable, Sendable {
    let id: String
    let name: String
    var bundleID: String?
    var url: URL?

    static func outerApplication(_ url: URL?) -> URL? {
        guard let url, let index = url.pathComponents.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(url.pathComponents[...index])),
                   isDirectory: true)
    }

    static func choose(executable: URL, bundleID: String?, ownApp: AppIdentity?,
                       responsibleApp: AppIdentity?, isHelper: Bool) -> Self? {
        if let ownApp { return ownApp }
        if let app = responsibleApp, isHelper { return app }
        if bundleID == "com.apple.audio.SystemSoundServer" || executable.lastPathComponent == "SystemSoundServer" {
            return Self(id: "com.apple.audio.SystemSoundServer", name: "System Sounds")
        }
        // Launch daemons, unowned XPC services and system assistants have no meaningful
        // user control. Standalone audio tools (including afplay) retain an executable-path ID.
        let path = executable.path
        guard !isHelper, !["/System/", "/usr/libexec/", "/usr/sbin/", "/Library/Apple/"].contains(where: path.hasPrefix)
        else { return nil }
        return Self(id: bundleID ?? path, name: executable.lastPathComponent, bundleID: bundleID)
    }
}

struct ProcessMember: Hashable, Sendable {
    let object: AudioObjectID
    let pid: pid_t
    let playing: Bool
}

struct SourceGroup: Equatable, Sendable {
    let app: AppIdentity
    var members: [ProcessMember]
    var playing: Bool { members.contains(where: \.playing) }

    static func group(_ discovered: [(AppIdentity, ProcessMember)], previous: [Self]) -> [Self] {
        var groups: [String: Self] = [:], order: [String] = []
        for (app, member) in discovered {
            if groups[app.id] == nil {
                groups[app.id] = Self(app: app, members: [])
                order.append(app.id)
            }
            groups[app.id]?.members.append(member)
        }
        let existing = previous.map(\.app.id).filter { groups[$0] != nil }
        let known = Set(existing)
        return (existing + order.filter { !known.contains($0) }).compactMap { groups[$0] }
    }

    /// The processes an app's tap covers. In standby that is every audio process it has, so
    /// whichever one plays first is already silenced. A running tap takes on what plays and
    /// sheds only what no longer exists: each edit to a tap that is being read is a risk.
    static func tapped(playing: [AudioObjectID], standby: Bool, current: [AudioObjectID], all: [AudioObjectID]) -> [AudioObjectID] {
        let kept = standby ? all : current.filter(Set(all).contains)
        return Set(playing).union(kept).sorted()
    }
}

enum Discovery {
    // launchd reparents WebKit XPC services. The responsibility API resolves their actual
    // host even with several browsers/WebViews open. Falling back to ancestry is conservative.
    private typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t
    private static let responsible: ResponsiblePID? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
            .map { unsafeBitCast($0, to: ResponsiblePID.self) }
    }()

    static func identity(pid: pid_t, bundleID: String?) -> AppIdentity? {
        guard pid > 1, pid != getpid(), let executable = executable(pid) else { return nil }
        let bundle = bundleID.flatMap { $0.isEmpty ? nil : $0 }
        let outer = AppIdentity.outerApplication(executable)
        var app = application(outer)
        if app == nil, let registered = NSRunningApplication(processIdentifier: pid),
           let url = registered.bundleURL, url.pathExtension == "app",
           registered.executableURL == executable || (bundle != nil && registered.bundleIdentifier == bundle) {
            app = application(AppIdentity.outerApplication(url))
        }
        let helper = executable.path.contains(".xpc/") || executable.path.contains(".appex/")
            || bundle?.hasPrefix("com.apple.WebKit.") == true
        var host: AppIdentity?
        if helper {
            if let owner = responsible?(pid), owner > 1, owner != pid {
                host = application(AppIdentity.outerApplication(Self.executable(owner)))
            }
            var parent = pid
            for _ in 0..<12 where host == nil {
                var info = proc_bsdinfo()
                guard proc_pidinfo(parent, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0,
                      info.pbi_ppid > 1, info.pbi_ppid != parent else { break }
                parent = pid_t(info.pbi_ppid)
                host = application(AppIdentity.outerApplication(Self.executable(parent)))
            }
        }
        let result = AppIdentity.choose(executable: executable, bundleID: bundle, ownApp: app,
                                        responsibleApp: host, isHelper: helper)
        if let mine = Bundle.main.bundleIdentifier, Bundle.main.bundleURL.pathExtension == "app",
           result?.bundleID == mine { return nil }
        return result
    }

    private static func executable(_ pid: pid_t) -> URL? {
        var bytes = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = bytes.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress!, UInt32($0.count)) }
        guard count > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self))
    }

    private static func application(_ url: URL?) -> AppIdentity? {
        guard let url, let bundle = Bundle(url: url) else { return nil }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        return AppIdentity(id: bundle.bundleIdentifier ?? url.path, name: name, bundleID: bundle.bundleIdentifier, url: url)
    }

    static func kind(_ device: AudioObjectID, streams: [UInt32]) -> OutputDevice.Kind {
        switch Property(device, kAudioDevicePropertyTransportType).value(UInt32.self) {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .bluetooth
        case kAudioDeviceTransportTypeAirPlay: return .airPlay
        case kAudioDeviceTransportTypeUSB: return .usb
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeThunderbolt: return .display
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual: return .virtual
        case kAudioDeviceTransportTypeBuiltIn:
            let phones = streams.contains { Property($0, kAudioStreamPropertyTerminalType).value(UInt32.self) == kAudioStreamTerminalTypeHeadphones }
            let source = Property(device, kAudioDevicePropertyDataSource, outputScope).value(UInt32.self)
            // Built-in headphone jacks report FourCC 'hdpn' as their active data source.
            let builtInHeadphonesDataSource: UInt32 = 0x6864706E
            return phones || source == builtInHeadphonesDataSource ? .headphones : .builtInSpeaker
        default: return .other
        }
    }
}
