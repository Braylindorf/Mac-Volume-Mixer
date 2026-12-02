// swift-tools-version: 6.2
import PackageDescription

// Volume Mixer — a per-app volume mixer for macOS 27.
// Zero third-party dependencies. Native Core Audio process taps and Liquid Glass UI.

let package = Package(
    name: "VolumeMixer",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "VolumeMixer", targets: ["VolumeMixer"]),
    ],
    targets: [
        // Shared contract: models + protocols every other module speaks. No logic beyond previews.
        .target(name: "MixerKit"),

        // Core Audio engine: process taps, real-time gain, meters, routing, persistence.
        .target(name: "MixerEngine", dependencies: ["MixerKit"]),

        // Liquid Glass panel UI. Depends only on the contract, never on the engine.
        .target(name: "MixerUI", dependencies: ["MixerKit"]),

        // The app: menu bar item, panel window, hotkey, launch at login. Wires engine + UI.
        .executableTarget(name: "VolumeMixer", dependencies: ["MixerKit", "MixerEngine", "MixerUI"]),

        // Engine harness: a CLI that drives the real engine without any UI.
        .executableTarget(name: "MixerProbe", dependencies: ["MixerKit", "MixerEngine"]),

        // UI harness: shows the panel in a plain window against the preview mixer.
        .executableTarget(name: "MixerGallery", dependencies: ["MixerKit", "MixerUI"]),

        .testTarget(name: "MixerKitTests", dependencies: ["MixerKit"]),
        .testTarget(name: "MixerEngineTests", dependencies: ["MixerKit", "MixerEngine"]),
        .testTarget(name: "MixerUITests", dependencies: ["MixerKit", "MixerUI"]),
    ],
    swiftLanguageModes: [.v6]
)
