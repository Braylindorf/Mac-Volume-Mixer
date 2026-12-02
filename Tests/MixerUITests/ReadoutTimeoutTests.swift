import MixerKit
import Testing
@testable import MixerUI

/// The readout that follows a keyboard or scroll adjustment is the only thing the panel
/// schedules for later. It has to end with the panel, and one adjustment has to replace the
/// one before it.
@Suite @MainActor struct ReadoutTimeoutTests {
    private func store() -> (PanelStore, String) {
        let mixer = PreviewMixer(scenario: .busy)
        return (PanelStore(mixer: mixer), mixer.sources[0].id)
    }

    @Test func closingThePanelEndsEveryReadoutAtOnce() {
        let (store, id) = store()
        for _ in 0..<40 {
            store.markAdjusting(PanelStore.masterKey)
            store.markAdjusting(id)
        }
        #expect(store.masterAdjusting)
        #expect(store.rows[id]?.isAdjusting == true)

        store.panelDidClose()

        #expect(!store.masterAdjusting)
        #expect(store.rows[id]?.isAdjusting == false)
        #expect(!store.hasPendingReadoutTimeout)
    }

    @Test func aLaterAdjustmentReplacesTheEarlierTimeout() async throws {
        let (store, id) = store()
        store.markAdjusting(PanelStore.masterKey)
        store.markAdjusting(id)
        try await Task.sleep(for: .milliseconds(800))
        store.markAdjusting(PanelStore.masterKey)
        store.markAdjusting(id)

        // Past the first deadline (1.2 s), inside the second (2.0 s).
        try await Task.sleep(for: .milliseconds(700))
        #expect(store.masterAdjusting)
        #expect(store.rows[id]?.isAdjusting == true)

        try await Task.sleep(for: .milliseconds(900))
        #expect(!store.masterAdjusting)
        #expect(store.rows[id]?.isAdjusting == false)
        #expect(!store.hasPendingReadoutTimeout)
    }
}
