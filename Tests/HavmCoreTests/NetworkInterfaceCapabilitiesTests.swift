import Darwin
import Foundation
import Testing
@testable import HavmCore

/// Tests for bridged-interface TSO capability detection (`SIOCGIFCAP`, issue #30).
@Suite struct NetworkInterfaceCapabilitiesTests {

    @Test("No warning when both TSO4 and TSO6 are enabled", arguments: [
        IFCAP_TSO,
        Int32(0x6460), // 10GbE / Wi-Fi: TSO4, TSO6, CHANNEL_IO, PARTIAL_CSUM, ZEROINVERT_CSUM
        Int32(0x0460), // Thunderbolt: TSO4, TSO6, CHANNEL_IO
        Int32(0x0063), // bridge0: RXCSUM, TXCSUM, TSO4, TSO6
    ])
    func fullTSOProducesNoWarning(enabled: Int32) {
        let caps = NetworkInterfaceCapabilities(supported: enabled, enabled: enabled)
        #expect(caps.hasTSO4)
        #expect(caps.hasTSO6)
        #expect(caps.hasFullTSO)
        #expect(NetworkInterfaceCapabilities.tsoWarning(for: "en0", capabilities: caps) == nil)
    }

    @Test("Missing both TSO4 and TSO6 warns with interface name and docs link", arguments: [
        Int32(0x050b), // Broadcom 57762-A0 (Mac mini M1/M4 1GbE): RXCSUM, TXCSUM, VLAN_HWTAGGING, AV, CHANNEL_IO
        Int32(0x0404), // VLAN_MTU, CHANNEL_IO
        Int32(0),
    ])
    func missingBothTSOFlagsWarns(enabled: Int32) throws {
        let caps = NetworkInterfaceCapabilities(supported: enabled, enabled: enabled)
        #expect(!caps.hasTSO4)
        #expect(!caps.hasTSO6)
        #expect(!caps.hasFullTSO)

        let warning = try #require(
            NetworkInterfaceCapabilities.tsoWarning(for: "en0", capabilities: caps)
        )
        #expect(warning.contains("'en0'"))
        #expect(warning.contains("TSO4/TSO6"))
        #expect(warning.contains(NetworkInterfaceCapabilities.tsoDocsURL))
    }

    @Test("Partial TSO reports only the missing flag")
    func partialTSOReportsMissingFlag() throws {
        let onlyTSO4 = NetworkInterfaceCapabilities(supported: IFCAP_TSO, enabled: IFCAP_TSO4)
        let warn4 = try #require(
            NetworkInterfaceCapabilities.tsoWarning(for: "en5", capabilities: onlyTSO4)
        )
        #expect(warn4.contains("'en5'"))
        #expect(warn4.contains("TSO6"))
        #expect(!warn4.contains("TSO4/TSO6"))

        let onlyTSO6 = NetworkInterfaceCapabilities(supported: IFCAP_TSO, enabled: IFCAP_TSO6)
        let warn6 = try #require(
            NetworkInterfaceCapabilities.tsoWarning(for: "en5", capabilities: onlyTSO6)
        )
        #expect(warn6.contains("'en5'"))
        #expect(warn6.contains("TSO4"))
        #expect(!warn6.contains("TSO4/TSO6"))
    }

    @Test("Warning reflects enabled options even when hardware supports TSO")
    func disabledHardwareTSOStillWarns() throws {
        let caps = NetworkInterfaceCapabilities(supported: IFCAP_TSO, enabled: 0)
        let warning = try #require(
            NetworkInterfaceCapabilities.tsoWarning(for: "en0", capabilities: caps)
        )
        #expect(warning.contains("TSO4/TSO6"))
    }

    @Test("Live SIOCGIFCAP query succeeds for loopback lo0")
    func liveQuerySucceedsForLoopback() throws {
        let caps = try #require(NetworkInterfaceCapabilities.query(interface: "lo0"))
        #expect(!caps.hasFullTSO)
        let warning = try #require(NetworkInterfaceCapabilities.tsoWarning(for: "lo0"))
        #expect(warning.contains("'lo0'"))
    }

    @Test("Invalid or nonexistent interface names return nil without warning", arguments: [
        "",
        "havm_nonexistent0",
        String(repeating: "a", count: Int(IFNAMSIZ)), // exact IFNAMSIZ leaves no room for NUL
        "lo0\0extra",
    ])
    func invalidOrMissingInterfaceReturnsNil(name: String) {
        #expect(NetworkInterfaceCapabilities.query(interface: name) == nil)
        #expect(NetworkInterfaceCapabilities.tsoWarning(for: name) == nil)
    }
}
