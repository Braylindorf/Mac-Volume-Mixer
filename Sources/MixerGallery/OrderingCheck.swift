#if DEBUG
import Foundation
import MixerKit
@testable import MixerUI

/// Logic check of the panel's ordering rules against the real `PanelStore`
/// (debug builds only; uses @testable). Prints PASS/FAIL per rule.
@MainActor
enum OrderingCheck {
    static func run() async {
        let mixer = GalleryMixer(scenario: .busy)
        let store = PanelStore(mixer: mixer)
        store.start()
        func short(_ ids: [String]) -> String { ids.map { $0.split(separator: ".").last.map(String.init) ?? $0 }.joined(separator: ",") }
        func settle() async { try? await Task.sleep(for: .milliseconds(50)) }
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            print("\(ok ? "PASS" : "FAIL") \(name): \(detail)")
            if !ok { failures += 1 }
        }

        check("playing lead, customized next, idle collapsed",
              store.mainIDs == ["com.apple.Music", "com.apple.Safari", "com.apple.FaceTime", "com.apple.podcasts"]
              && store.idleIDs == ["com.apple.MobileSMS"],
              "main=\(short(store.mainIDs)) idle=\(short(store.idleIDs))")

        store.isPointerInList = true
        mixer.setPlaying(true, for: "com.apple.podcasts")
        mixer.remove("com.apple.Safari")
        await settle()
        check("frozen while pointing: nothing moves, quit app stays dimmed",
              store.mainIDs == ["com.apple.Music", "com.apple.Safari", "com.apple.FaceTime", "com.apple.podcasts"]
              && store.rows["com.apple.Safari"]?.isGone == true,
              "main=\(short(store.mainIDs)) safariGone=\(store.rows["com.apple.Safari"]?.isGone == true)")

        mixer.setPlaying(true, for: "com.apple.MobileSMS")
        await settle()
        check("collapsed idle app that starts playing appends at the end",
              store.mainIDs.last == "com.apple.MobileSMS" && store.mainIDs.first == "com.apple.Music",
              "main=\(short(store.mainIDs))")

        store.isPointerInList = false
        await settle()
        check("pointer leaves: quit app removed, order settles",
              store.mainIDs == ["com.apple.Music", "com.apple.FaceTime", "com.apple.podcasts", "com.apple.MobileSMS"],
              "main=\(short(store.mainIDs))")

        mixer.setPlaying(false, for: "com.apple.Music")
        await settle()
        check("no demotion while open: Music stops but keeps its place",
              store.mainIDs.first == "com.apple.Music", "main=\(short(store.mainIDs))")

        store.beginInteraction()
        mixer.add(AudioSource(id: "com.apple.Maps", name: "Maps", isPlaying: true))
        await settle()
        check("while a slider is held, a new app appends",
              store.mainIDs.last == "com.apple.Maps" && store.mainIDs.first == "com.apple.Music",
              "main=\(short(store.mainIDs))")
        store.endInteraction()

        store.panelDidOpen()
        check("next open: true order (recently heard still leads, untouched idle collapse)",
              store.mainIDs.first == "com.apple.Music" && store.idleIDs.isEmpty,
              "main=\(short(store.mainIDs)) idle=\(short(store.idleIDs)) (Music played <20 s ago)")

        store.setVolume(0.5, for: "com.apple.FaceTime")
        check("setVolume writes through to exactly one row model",
              store.rows["com.apple.FaceTime"]?.volume == 0.5, "FaceTime row volume=\(store.rows["com.apple.FaceTime"]?.volume ?? -1)")

        print(failures == 0 ? "ordering: all rules hold" : "ordering: \(failures) failure(s)")
    }
}
#endif
