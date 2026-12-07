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

// MARK: Slurm account translation

private let wangcs = [ProjectGroupPairing(["nibi": "def-wangcs", "tamia": "aip-wangcs"])]
private let nibiAccounts = ["def-wangcs_cpu", "def-wangcs_gpu"]
private let tamiaAccounts = ["aip-wangcs"]

@Test func slurmAccountGroupDropsTheCPUOrGPUSuffix() {
    #expect(SlurmAccount.group(of: "def-wangcs_gpu") == "def-wangcs")
    #expect(SlurmAccount.group(of: "def-wangcs_cpu") == "def-wangcs")
    #expect(SlurmAccount.group(of: "aip-wangcs") == "aip-wangcs")
    #expect(SlurmAccount.group(of: "rrg-x_gpux") == "rrg-x_gpux")
}

@Test func aSuffixedAccountMapsToThePairedPlainAccount() {
    for account in nibiAccounts {
        #expect(
            SlurmAccount.translate(account, from: "nibi", to: "tamia", pairings: wangcs, destinationAccounts: tamiaAccounts, usesGPUs: true)
                == "aip-wangcs"
        )
    }
}

@Test func aPlainAccountPicksTheGPUOrCPUAccountTheDestinationHas() {
    #expect(
        SlurmAccount.translate("aip-wangcs", from: "tamia", to: "nibi", pairings: wangcs, destinationAccounts: nibiAccounts, usesGPUs: true)
            == "def-wangcs_gpu"
    )
    #expect(
        SlurmAccount.translate("aip-wangcs", from: "tamia", to: "nibi", pairings: wangcs, destinationAccounts: nibiAccounts, usesGPUs: false)
            == "def-wangcs_cpu"
    )
}

@Test func withoutAPairingTheGroupStaysAndOnlyTheSuffixFollowsTheDestination() {
    #expect(
        SlurmAccount.translate("def-wangcs_cpu", from: "nibi", to: "rorqual", pairings: [], destinationAccounts: nibiAccounts, usesGPUs: true)
            == "def-wangcs_gpu"
    )
    #expect(
        SlurmAccount.translate("def-wangcs_gpu", from: "nibi", to: "other", pairings: [], destinationAccounts: ["def-wangcs"], usesGPUs: true)
            == "def-wangcs"
    )
}

@Test func unknownDestinationAccountsKeepTheSourcesNamingStyle() {
    #expect(SlurmAccount.translate("def-wangcs_cpu", from: "nibi", to: "tamia", pairings: wangcs, destinationAccounts: [], usesGPUs: true) == "aip-wangcs_gpu")
    #expect(SlurmAccount.translate("aip-wangcs", from: "tamia", to: "nibi", pairings: wangcs, destinationAccounts: [], usesGPUs: true) == "def-wangcs")
}

// MARK: Pairing text in Settings

@Test func aPairingParsesFromAndFormatsToTheSettingsText() throws {
    let pairing = try #require(ProjectGroupPairing(parsing: " tamia = aip-wangcs ,nibi=def-wangcs "))

    #expect(pairing.groupsByCluster == ["nibi": "def-wangcs", "tamia": "aip-wangcs"])
    #expect(pairing.text == "nibi=def-wangcs, tamia=aip-wangcs")
    #expect(ProjectGroupPairing(parsing: pairing.text) == pairing)
}

@Test func pairingTextNeedsTwoDistinctClustersWithGroups() {
    #expect(ProjectGroupPairing(parsing: "nibi=def-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "nibi=, tamia=aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "=def-wangcs, tamia=aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "nibi=def-wangcs, Nibi=aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "nibi def-wangcs, tamia aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "") == nil)
}
