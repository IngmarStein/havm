import Darwin

// MARK: - Network interface capabilities

/// Hardware/driver offload capabilities reported by a macOS network interface
/// via `SIOCGIFCAP` (the same ioctl `ifconfig -m` reads).
///
/// Apple's Virtualization framework advertises TSO to Linux guests over
/// virtio-net without exposing any offload control to the host process. When
/// the bridged physical NIC lacks TSO4/TSO6 (such as the 1 GbE Broadcom
/// `AppleBCM5701Ethernet` controller in stock Mac mini M1/M4 models), the
/// guest's 64 KB TSO/GSO frames are dropped or mis-segmented on egress,
/// collapsing TCP upload throughput (issue #30). havm cannot disable guest TSO
/// from the host side, so it detects the condition at VM creation and warns
/// with a link to the guest-side workaround.
public struct NetworkInterfaceCapabilities: Sendable, Equatable {
    /// Capabilities the interface supports (`if_capabilities` / `ifr_reqcap`,
    /// printed as `capabilities=` by `ifconfig -m`).
    public let supported: Int32

    /// Capabilities currently enabled on the interface (`if_capenable` /
    /// `ifr_curcap`, printed as `options=` by `ifconfig`).
    public let enabled: Int32

    public init(supported: Int32, enabled: Int32) {
        self.supported = supported
        self.enabled = enabled
    }

    public var hasTSO4: Bool { (enabled & IFCAP_TSO4) != 0 }
    public var hasTSO6: Bool { (enabled & IFCAP_TSO6) != 0 }
    public var hasFullTSO: Bool { hasTSO4 && hasTSO6 }

    /// Documentation anchor describing the bridge-mode TSO upload issue and
    /// persistent guest-side udev workaround.
    public static let tsoDocsURL =
        "https://ingmarstein.github.io/havm/configuration.html#slow-uploads-in-bridge-mode"

    /// `SIOCGIFCAP` (`_IOWR('i', 91, struct ifreq)` from `<sys/sockio.h>`).
    /// Swift does not import `_IOWR(...)` macros because they expand with
    /// `sizeof(struct ifreq)`, so compute the request code directly from the
    /// Darwin ioctl encoding constants.
    private static let siocgifcap: UInt = UInt(IOC_INOUT)
        | ((UInt(MemoryLayout<ifreq>.size) & UInt(IOCPARM_MASK)) << 16)
        | (UInt(UInt8(ascii: "i")) << 8)
        | 91

    /// Query `SIOCGIFCAP` for a BSD interface name (e.g. `"en0"`).
    /// Returns `nil` if the name is invalid, the interface does not exist,
    /// or the interface does not support capability queries.
    public static func query(interface: String) -> NetworkInterfaceCapabilities? {
        let utf8 = interface.utf8
        // `ifr_name` holds IFNAMSIZ bytes including the trailing NUL.
        guard !utf8.isEmpty,
              utf8.count < Int(IFNAMSIZ),
              !utf8.contains(0) else {
            return nil
        }

        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var ifr = ifreq()
        withUnsafeMutableBytes(of: &ifr.ifr_name) { dst in
            interface.utf8CString.withUnsafeBytes { src in
                dst.copyBytes(from: src.prefix(dst.count))
            }
        }

        guard ioctl(fd, siocgifcap, &ifr) == 0 else {
            return nil
        }

        return NetworkInterfaceCapabilities(
            supported: ifr.ifr_ifru.ifru_cap.0,
            enabled: ifr.ifr_ifru.ifru_cap.1
        )
    }

    /// Return a startup warning if `interface` lacks TSO4 or TSO6 offload,
    /// or `nil` when both are enabled or capabilities cannot be queried.
    public static func tsoWarning(for interface: String) -> String? {
        guard let capabilities = query(interface: interface) else {
            return nil
        }
        return tsoWarning(for: interface, capabilities: capabilities)
    }

    /// Pure formatter for a queried capability set, separated from the ioctl
    /// so unit tests can cover every TSO flag combination deterministically.
    static func tsoWarning(
        for interface: String,
        capabilities: NetworkInterfaceCapabilities
    ) -> String? {
        let missing: String
        switch (capabilities.hasTSO4, capabilities.hasTSO6) {
        case (true, true):
            return nil
        case (false, false):
            missing = "TSO4/TSO6"
        case (false, true):
            missing = "TSO4"
        case (true, false):
            missing = "TSO6"
        }

        return "Network: Bridge interface '\(interface)' lacks \(missing) offload — "
            + "guest TCP uploads may be very slow under Apple Virtualization. "
            + "See \(tsoDocsURL) for a guest-side workaround."
    }
}
