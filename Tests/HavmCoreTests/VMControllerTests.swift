import Foundation
import Testing
import Virtualization
@testable import HavmCore

/// Regression tests for the CONFIG disk wiring.
///
/// The disk can only reach the guest as a child of an XHCI controller, so
/// gating the controller on `usb.enabled` silently dropped it and killed SSH
/// on port 22222 (issue #12). `usb.enabled` governs accessory passthrough.
@Suite struct VMControllerTests {

    /// A real CONFIG disk image on disk, handed to `body` as a file path.
    private func withConfigDisk<T>(_ body: (String) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("havm-config-\(UUID().uuidString).img")
        let disk = try ConfigDiskBuilder.build(
            authorizedKey: Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA test\n".utf8)
        )
        try disk.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try body(url.path)
    }

    /// A path that exists only long enough to name a file that isn't there.
    private func missingConfigDiskPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("havm-absent-\(UUID().uuidString).img")
            .path
    }

    @Test("CONFIG disk is attached when USB passthrough is disabled")
    func configDiskSurvivesUSBDisabled() throws {
        try withConfigDisk { path in
            let controller = try VMController.makeUSBController(
                configDiskPath: path,
                usbEnabled: false
            )
            let usbDevices = try #require(
                controller?.usbDevices,
                "CONFIG disk must create the controller that carries it"
            )
            #expect(usbDevices.contains { $0 is VZUSBMassStorageDeviceConfiguration })
        }
    }

    @Test("Controller is provisioned for hot-attach when USB is enabled")
    func controllerExistsForPassthrough() throws {
        let controller = try VMController.makeUSBController(
            configDiskPath: missingConfigDiskPath(),
            usbEnabled: true
        )
        #expect(controller?.usbDevices.isEmpty == true,
                "No devices at boot, but accessories need a controller to attach to")
    }

    @Test("No controller without a CONFIG disk or passthrough")
    func noControllerWithoutDevicesOrPassthrough() throws {
        let controller = try VMController.makeUSBController(
            configDiskPath: missingConfigDiskPath(),
            usbEnabled: false
        )
        #expect(controller == nil)
    }

    @Test("Guest agent console device attaches org.qemu.guest_agent.0 with correctly wired pipes")
    func guestAgentConsoleDeviceConfiguration() async throws {
        let (device, agent) = VMController.makeGuestAgentConsoleDevice()
        defer { agent.close() }

        #expect(!agent.isConnected)
        let port = try #require(device.ports[0])
        #expect(port.name == GuestAgent.portName)
        #expect(!port.isConsole)
        let attachment = try #require(port.attachment as? VZFileHandleSerialPortAttachment)
        let guestRead = try #require(attachment.fileHandleForReading)
        let guestWrite = try #require(attachment.fileHandleForWriting)
        defer {
            try? guestRead.close()
            try? guestWrite.close()
        }

        // Verify the host-to-guest and guest-to-host pipe directions are not
        // swapped by running a real sync + shutdown handshake through the
        // attachment's guest-side handles (off Swift's cooperative pool so
        // blocking reads cannot starve low-core CI runners).
        agent.markPortOpen(true)
        let peer = PeerWork(label: "havm.test.vmcontroller-qga-peer") { () -> String? in
            var buf = Data()
            func readLine() -> String? {
                var chunk = [UInt8](repeating: 0, count: 512)
                let deadline = Date().addingTimeInterval(5)
                while true {
                    if let nl = buf.firstIndex(of: UInt8(ascii: "\n")) {
                        let raw = Data(buf[..<nl])
                        buf.removeSubrange(...nl)
                        return String(data: GuestAgent.stripSentinelPrefix(raw), encoding: .utf8)
                    }
                    let remainingMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000.0))
                    guard remainingMs > 0 else { return nil }
                    var pfd = pollfd(fd: guestRead.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let ready = Darwin.poll(&pfd, 1, remainingMs)
                    if ready < 0 && errno == EINTR { continue }
                    guard ready > 0 else { return nil }
                    let n = Darwin.read(guestRead.fileDescriptor, &chunk, chunk.count)
                    guard n > 0 else { return nil }
                    buf.append(contentsOf: chunk[0..<n])
                }
            }
            guard let syncLine = readLine(),
                  let data = syncLine.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let args = json["arguments"] as? [String: Any],
                  let syncID = args["id"] as? Int else {
                return nil
            }
            try? guestWrite.write(contentsOf: Data([0xFF]) + Data("{\"return\":\(syncID)}\n".utf8))
            return readLine()
        }

        let result = await agent.shutdown(timeout: 2)
        let command = await peer.value()

        #expect(result == .accepted)
        #expect(command?.contains("guest-shutdown") == true)
    }
}
