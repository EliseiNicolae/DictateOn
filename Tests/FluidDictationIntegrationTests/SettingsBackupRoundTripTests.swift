import AppKit
@testable import Roger_That_Debug
import SwiftUI
import XCTest

@MainActor
final class SettingsBackupRoundTripTests: XCTestCase {
    func testModernBackupExportsAndRestoresSettings() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let payload = settings.makeBackupPayload()
            let encoded = try JSONEncoder().encode(payload)
            try settings.restore(from: JSONDecoder().decode(SettingsBackupPayload.self, from: encoded))
            XCTAssertEqual(settings.primaryDictationShortcuts, payload.primaryDictationShortcuts)
        }
    }

    func testOlderBackupWithRemovedMeetingFieldsStillDecodes() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsStore.shared.makeBackupPayload())) as? [String: Any])
        json["fluidMeetEnabled"] = true
        json["meetingRecordingShortcutEnabled"] = true
        json["meetingRecordingDefaults"] = ["isConfigured": true, "mode": "inRoom"]
        let decoded = try JSONDecoder().decode(SettingsBackupPayload.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.primaryDictationShortcuts, SettingsStore.shared.makeBackupPayload().primaryDictationShortcuts)
    }

    func testCustomAccentColorRoundTripsAndPresetClearsIt() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            XCTAssertEqual(Color(hex: "#3AC8C6")?.hexString, "#3AC8C6")

            settings.accentColorOption = .purple
            settings.customAccentColorHex = "#FF2D55"
            XCTAssertEqual(settings.accentColor.hexString, "#FF2D55")
            let encoded = try JSONEncoder().encode(settings.makeBackupPayload())

            settings.accentColorOption = .green
            XCTAssertNil(settings.customAccentColorHex)
            try settings.restore(from: JSONDecoder().decode(SettingsBackupPayload.self, from: encoded))
            XCTAssertEqual(settings.accentColorOption, .purple)
            XCTAssertEqual(settings.customAccentColorHex, "#FF2D55")

            settings.restore(from: try self.payload(removing: ["customAccentColorHex"]))
            XCTAssertNil(settings.customAccentColorHex)
        }
    }

    func testDictionaryPromptDelayDefaultsAndRejectsUnknownStoredValues() throws {
        try self.withSavedDefaults {
            let defaults = UserDefaults.standard
            let settings = SettingsStore.shared
            defaults.removeObject(forKey: "AutomaticDictionaryPromptDelay")
            XCTAssertEqual(settings.automaticDictionaryPromptDelay, .three)
            for invalid in [-1, 0, 999, 4000] {
                defaults.set(invalid, forKey: "AutomaticDictionaryPromptDelay")
                XCTAssertEqual(settings.automaticDictionaryPromptDelay, .three)
            }
        }
    }

    func testDictionaryPromptDelayBackupRoundTripAndLegacyPreservation() throws {
        try self.withSavedDefaults {
            let settings = SettingsStore.shared
            let enabled = settings.automaticDictionaryLearningEnabled
            let frequency = settings.automaticDictionarySuggestionFrequency
            for delay in SettingsStore.AutomaticDictionaryPromptDelay.allCases {
                settings.automaticDictionaryPromptDelay = delay
                let data = try JSONEncoder().encode(settings.makeBackupPayload())
                let payload = try JSONDecoder().decode(SettingsBackupPayload.self, from: data)
                settings.automaticDictionaryPromptDelay = .three
                settings.restore(from: payload)
                XCTAssertEqual(settings.automaticDictionaryPromptDelay, delay)
                XCTAssertEqual(settings.automaticDictionaryLearningEnabled, enabled)
                XCTAssertEqual(settings.automaticDictionarySuggestionFrequency, frequency)
            }
            let legacy = try self.payload(removing: ["automaticDictionaryPromptDelay"])
            settings.automaticDictionaryPromptDelay = .threeQuarters
            settings.restore(from: legacy)
            XCTAssertEqual(settings.automaticDictionaryPromptDelay, .threeQuarters)
        }
    }

    private func payload(removing keys: [String]) throws -> SettingsBackupPayload {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsStore.shared.makeBackupPayload())) as? [String: Any])
        for key in keys {
            json.removeValue(forKey: key)
        }
        return try JSONDecoder().decode(SettingsBackupPayload.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func withSavedDefaults(_ body: () throws -> Void) throws {
        let defaults = UserDefaults.standard
        let domain = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let original = defaults.persistentDomain(forName: domain)
        defer {
            if let original {
                defaults.setPersistentDomain(original, forName: domain)
            } else {
                defaults.removePersistentDomain(forName: domain)
            }
        }
        try body()
    }
}
