import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func resubmitSettingsDefaultToOffWith24Hours() {
    let settings = AppSettings()

    #expect(settings.autoResubmitEnabled == false)
    #expect(settings.autoResubmitWaitInterval == .hours24)
    #expect(settings.emailResubmitFailuresEnabled == false)
}

@Test func resubmitSettingsDecodeFromJSONWithoutTheNewKeys() throws {
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))

    #expect(settings.autoResubmitEnabled == false)
    #expect(settings.autoResubmitWaitInterval == .hours24)
    #expect(settings.emailResubmitFailuresEnabled == false)
}

@Test func resubmitSettingsRoundTripThroughJSON() throws {
    let original = AppSettings(
        autoResubmitEnabled: true,
        autoResubmitWaitInterval: .hours48,
        emailResubmitFailuresEnabled: true
    )

    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(original))

    #expect(decoded.autoResubmitEnabled)
    #expect(decoded.autoResubmitWaitInterval == .hours48)
    #expect(decoded.emailResubmitFailuresEnabled)
}

@Test func resubmitWaitIntervalOffersFiveChoicesInSeconds() {
    #expect(ResubmitWaitInterval.allCases.map(\.rawValue) == [12, 18, 24, 36, 48])
    #expect(ResubmitWaitInterval.hours12.seconds == 43_200)
    #expect(ResubmitWaitInterval.hours48.seconds == 172_800)
}

@Test func resubmitFailureEmailNeedsTheCheckboxAndASavedAddress() {
    #expect(AppSettings(notificationEmail: "me@example.com", emailResubmitFailuresEnabled: true).shouldEmailResubmitFailures)
    #expect(!AppSettings(notificationEmail: "  ", emailResubmitFailuresEnabled: true).shouldEmailResubmitFailures)
    #expect(!AppSettings(notificationEmail: "me@example.com", emailResubmitFailuresEnabled: false).shouldEmailResubmitFailures)
}

@Test func projectGroupPairingsDefaultToEmptyAndDecodeFromOldSettings() throws {
    #expect(AppSettings().projectGroupPairings.isEmpty)

    let old = #"{"autoResubmitEnabled":true,"autoResubmitWaitInterval":36}"#
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))

    #expect(settings.autoResubmitEnabled)
    #expect(settings.projectGroupPairings.isEmpty)
}

@Test func projectGroupPairingsRoundTripThroughJSON() throws {
    let pairing = ProjectGroupPairing(["nibi": "def-wangcs", "tamia": "aip-wangcs"])
    let original = AppSettings(projectGroupPairings: [pairing])

    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(original))

    #expect(decoded.projectGroupPairings == [pairing])
}

@Test func aPairingNamesTheSameAllocationOnEachCluster() {
    let pairing = ProjectGroupPairing(["nibi": "def-wangcs", "tamia": "aip-wangcs"])

    #expect(pairing.pairedGroup(for: "def-wangcs", from: "nibi", to: "tamia") == "aip-wangcs")
    #expect(pairing.pairedGroup(for: "aip-wangcs", from: "tamia", to: "nibi") == "def-wangcs")
    #expect(pairing.pairedGroup(for: "def-other", from: "nibi", to: "tamia") == nil)
    #expect(pairing.pairedGroup(for: "def-wangcs", from: "nibi", to: "rorqual") == nil)
}
