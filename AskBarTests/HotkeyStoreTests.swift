import Testing
import Foundation
import Carbon.HIToolbox
@testable import AskBar

@Suite(.serialized)
@MainActor
struct HotkeyStoreTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "AskBarHotkeyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    @Test func defaultsMatchStealth() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HotkeyStore(defaults: defaults, storageKey: "test.hotkeys")

        #expect(store.combo(for: .reply) == HotkeyCombo(keyCode: UInt32(kVK_Space),
                                                       modifiers: UInt32(optionKey)))
        #expect(store.combo(for: .recap) == HotkeyCombo(keyCode: UInt32(kVK_ANSI_R),
                                                       modifiers: UInt32(optionKey)))
        #expect(store.combo(for: .followUp) == HotkeyCombo(keyCode: UInt32(kVK_ANSI_F),
                                                          modifiers: UInt32(optionKey)))
        #expect(store.display(for: .reply) == "⌥Space")
    }

    @Test func assignmentPersistsAcrossStores() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "test.hotkeys"

        let first = HotkeyStore(defaults: defaults, storageKey: key)
        let custom = HotkeyCombo(keyCode: UInt32(kVK_ANSI_G), modifiers: UInt32(optionKey))
        #expect(first.set(custom, for: .reply))

        let second = HotkeyStore(defaults: defaults, storageKey: key)
        #expect(second.combo(for: .reply) == custom)
    }

    @Test func duplicateCombosAreRejected() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HotkeyStore(defaults: defaults, storageKey: "test.hotkeys")

        let recapCombo = store.combo(for: .recap)
        #expect(!store.set(recapCombo, for: .reply))
        #expect(store.validationError(for: recapCombo, excluding: .reply)?.contains("Recap") == true)
        #expect(store.combo(for: .reply) != recapCombo)
    }

    @Test func reservedAskBarShortcutsAreRejected() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HotkeyStore(defaults: defaults, storageKey: "test.hotkeys")

        let toggle = HotkeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | shiftKey))
        #expect(!store.set(toggle, for: .reply))
        #expect(store.validationError(for: toggle, excluding: .reply)?.contains("Reserved") == true)
    }

    @Test func resetAllRestoresDefaults() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HotkeyStore(defaults: defaults, storageKey: "test.hotkeys")

        #expect(store.set(HotkeyCombo(keyCode: UInt32(kVK_ANSI_G), modifiers: UInt32(cmdKey | optionKey)),
                          for: .followUp))
        store.resetAll()

        for mode in SuggestionMode.allCases {
            #expect(store.combo(for: mode) == HotkeyStore.defaultCombos[mode])
        }
    }

    @Test func screenSolveDefaultsToOptionShiftSAndPersists() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = HotkeyStore(defaults: defaults, storageKey: "test.hotkeys",
                                screenSolveStorageKey: "test.screenSolve")
        #expect(first.screenSolveCombo == HotkeyCombo(keyCode: UInt32(kVK_ANSI_S),
                                                      modifiers: UInt32(optionKey | shiftKey)))
        #expect(first.screenSolveCombo.display == "⌥⇧S")

        let custom = HotkeyCombo(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(optionKey | shiftKey))
        #expect(first.setScreenSolve(custom))

        let second = HotkeyStore(defaults: defaults, storageKey: "test.hotkeys",
                                 screenSolveStorageKey: "test.screenSolve")
        #expect(second.screenSolveCombo == custom)
    }

    @Test func screenSolveAndSuggestionsCannotShareACombo() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HotkeyStore(defaults: defaults, storageKey: "test.hotkeys",
                                screenSolveStorageKey: "test.screenSolve")

        #expect(!store.setScreenSolve(store.combo(for: .recap)))
        #expect(store.screenSolveValidationError(for: store.combo(for: .recap))?.contains("Recap") == true)

        let screen = store.screenSolveCombo
        #expect(!store.set(screen, for: .reply))
        #expect(store.validationError(for: screen, excluding: .reply)?.contains("Solve screen") == true)

        let toggle = HotkeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | shiftKey))
        #expect(store.screenSolveValidationError(for: toggle)?.contains("Reserved") == true)
    }
}
