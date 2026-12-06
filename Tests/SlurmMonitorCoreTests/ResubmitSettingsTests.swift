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
