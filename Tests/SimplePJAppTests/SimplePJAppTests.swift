import Darwin
import Foundation
import Testing
@testable import SimplePJ
@testable import SimplePJCore
@testable import SimplePJMCPCore

@Suite("SimplePJ App & Snapshot Tests")
@MainActor
struct SimplePJAppTests {
    @Test("SyntheticFleet populates groups, counts, and filters")
    func syntheticFleetFiltering() {
        let model = AppModel(startServices: false, persistEnabled: false)
        SyntheticFleet.load(into: model)

        #expect(model.fleet.projectors.count == 6)
        #expect(model.fleet.projectingCount == 3)
        #expect(model.fleet.shutterClosedCount == 2)
        #expect(model.fleet.standbyCount == 1)

        model.fleet.sidebarFilter = .tag("#cyclo")
        #expect(model.fleet.visibleProjectors.count == 2)

        model.fleet.sidebarFilter = .all
        model.fleet.searchQuery = "Barco"
        #expect(model.fleet.visibleProjectors.count == 1)
        #expect(model.fleet.visibleProjectors.first?.modelName == "UDX-4K32")
    }

    @Test("Offscreen PNG snapshots render for Cards, Table, and Sheets")
    func offscreenSnapshotsRender() {
        let model = AppModel(startServices: false, persistEnabled: false)
        SyntheticFleet.load(into: model)

        let cardsPNG = Snapshot.renderOffscreenPNG(model: model)
        #expect((cardsPNG?.count ?? 0) > 15_000)

        model.viewMode = .table
        let tablePNG = Snapshot.renderOffscreenPNG(model: model)
        #expect((tablePNG?.count ?? 0) > 15_000)
    }

    @Test("SimplePJMCPServer handles initialize, tools/list, and tools/call")
    func mcpServerProtocol() {
        let server = SimplePJMCPServer(transport: { method, path, _ in
            APIResponse(
                status: 200,
                data: Data("{\"ok\":true,\"method\":\"\(method)\",\"path\":\"\(path)\"}".utf8),
                contentType: "application/json"
            )
        })

        let initResp = server.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}") ?? ""
        #expect(initResp.contains("\"name\":\"simplepj\""))

        let listResp = server.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}") ?? ""
        #expect(listResp.contains("simplepj_shutter"))
        #expect(listResp.contains("simplepj_snapshot"))

        let callResp = server.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"simplepj_shutter\",\"arguments\":{\"target\":\"#face\",\"closed\":true}}}") ?? ""
        #expect(callResp.contains("/v1/shutter"))
    }

    @Test("Poll timer stays inactive when fleet is empty and activates only when projectors exist (G42)")
    func pollTimerIdleCompliance() {
        let fleet = FleetController(startServices: false, persistEnabled: false)
        fleet.pollInterval = .fiveSeconds
        #expect(!fleet.isPollTimerActive)

        let pj = fleet.addProjector(ip: "127.0.0.1", port: 4352)
        #expect(fleet.isPollTimerActive)

        fleet.removeProjectors(ids: [pj.id])
        #expect(!fleet.isPollTimerActive)
        fleet.stopAllServices()
    }

    @Test("Format.latency respects active language decimal separator (G56)")
    func latencyFormattingLocale() {
        let previous = Localization.current
        defer { Localization.current = previous }

        Localization.current = .fr
        #expect(Format.latency(1.2) == "1,2 ms")

        Localization.current = .en
        #expect(Format.latency(1.2) == "1.2 ms")
    }

    @Test("HTTP /v1/shutter video mode applies to all targets and handles split-packet POST + 400 Bad Request")
    func httpServerMultiTargetAndSplitPost() async throws {
        let s1 = PJLinkSimulatedServer(config: .init(name: "VP-1", initialPower: .on, initialShutter: .open, transitionDuration: 0))
        let s2 = PJLinkSimulatedServer(config: .init(name: "VP-2", initialPower: .on, initialShutter: .open, transitionDuration: 0))
        let p1 = try s1.start()
        let p2 = try s2.start()
        defer { s1.stop(); s2.stop() }

        let fleet = FleetController(startServices: false, persistEnabled: false)
        fleet.startHTTPServer(port: 0)
        defer { fleet.stopAllServices() }
        let httpPort = fleet.httpPort
        #expect(httpPort > 0)

        fleet.projectors = [
            Projector(ip: "127.0.0.1", port: p1, label: "A #face", connectionState: .online, power: .on, shutter: .open),
            Projector(ip: "127.0.0.1", port: p2, label: "B #face", connectionState: .online, power: .on, shutter: .open),
        ]

        // Send HTTP POST with headers and JSON body in two separate TCP writes on a background task
        // so MainActor remains free to service the HTTP server's dispatchHTTPRequest.
        func sendSplitPOST(path: String, body: String) async -> String {
            await Task.detached {
                let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard fd >= 0 else { return "" }
                defer { Darwin.close(fd) }
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = httpPort.bigEndian
                inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
                let conn = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard conn == 0 else { return "" }

                let bodyBytes = Array(body.utf8)
                let header = "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(bodyBytes.count)\r\nConnection: close\r\n\r\n"
                let headerBytes = Array(header.utf8)
                _ = headerBytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, headerBytes.count, 0) }
                usleep(20_000)
                _ = bodyBytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, bodyBytes.count, 0) }

                var out = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.recv(fd, &buf, buf.count, 0)
                    if n <= 0 { break }
                    out.append(contentsOf: buf[0..<n])
                }
                return String(decoding: out, as: UTF8.self)
            }.value
        }

        // 1. Invalid lens action -> 400 Bad Request (not 400 Not Found)
        let badResp = await sendSplitPOST(path: "/v1/lens", body: "{\"target\":\"all\",\"action\":\"bogus\"}")
        #expect(badResp.contains("HTTP/1.1 400 Bad Request"))

        // 2. Video mute across #face -> BOTH projectors must get videoMuted
        let okResp = await sendSplitPOST(path: "/v1/shutter", body: "{\"target\":\"#face\",\"closed\":true,\"mode\":\"video\"}")
        #expect(okResp.contains("HTTP/1.1 200 OK"))

        // Yield briefly so detached PJLink commands reach the loopback servers
        try? await Task.sleep(for: .milliseconds(250))

        let polled1 = PJLinkClient.poll(fleet.projectors[0], includeIdentity: false, includeClass2: false).updatedProjector
        let polled2 = PJLinkClient.poll(fleet.projectors[1], includeIdentity: false, includeClass2: false).updatedProjector
        #expect(polled1.shutter == .videoMuted)
        #expect(polled2.shutter == .videoMuted)
    }

    @Test("closeShutterInsteadOfPowerOff closes shutters on requested targets and dismisses sheet")
    func powerConfirmCloseShutterInstead() throws {
        let server = PJLinkSimulatedServer(config: .init(name: "VP-PWR", initialPower: .on, initialShutter: .open, transitionDuration: 0))
        let port = try server.start()
        defer { server.stop() }

        let model = AppModel(startServices: false, persistEnabled: false)
        let pj = Projector(ip: "127.0.0.1", port: port, connectionState: .online, power: .on, shutter: .open)
        model.fleet.projectors = [pj]
        model.powerConfirm = AppModel.PowerConfirmRequest(turnOn: false, targets: [pj])

        model.closeShutterInsteadOfPowerOff()
        #expect(model.powerConfirm == nil)

        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let polled = PJLinkClient.poll(pj, includeIdentity: false, includeClass2: false).updatedProjector
        #expect(polled.shutter == .videoAndAudioMuted)
        #expect(polled.power == .on)
    }

    @Test("shutterClosedCount and shutterClosed filter exclude standby projectors")
    func shutterClosedCountExcludesStandbyProjectors() {
        let model = AppModel(startServices: false, persistEnabled: false)
        SyntheticFleet.load(into: model)
        #expect(model.fleet.projectors.count == 6)
        #expect(model.fleet.projectingCount == 3)
        #expect(model.fleet.shutterClosedCount == 2)
        #expect(model.fleet.standbyCount == 1)
        model.fleet.sidebarFilter = .shutterClosed
        #expect(model.fleet.visibleProjectors.count == 2)
        #expect(model.fleet.visibleProjectors.allSatisfy { $0.power == .on && $0.isShutterClosed })
    }

    @Test("HTTP /v1/projectors validates port bounds and IPv4 without crashing")
    func httpAddProjectorValidatesPortAndIP() async {
        let fleet = FleetController(startServices: false, persistEnabled: false)
        fleet.startHTTPServer(port: 0)
        defer { fleet.stopAllServices() }
        let httpPort = fleet.httpPort
        #expect(httpPort > 0)

        func sendPOST(_ body: String) async -> String {
            await Task.detached {
                let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard fd >= 0 else { return "" }
                defer { Darwin.close(fd) }
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = httpPort.bigEndian
                inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
                let conn = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard conn == 0 else { return "" }
                let req = "POST /v1/projectors HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                let bytes = Array(req.utf8)
                _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, bytes.count, 0) }
                var out = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.recv(fd, &buf, buf.count, 0)
                    if n <= 0 { break }
                    out.append(contentsOf: buf[0..<n])
                }
                return String(decoding: out, as: UTF8.self)
            }.value
        }

        let badIP = await sendPOST("{\"ip\":\"not-an-ip\",\"port\":4352}")
        #expect(badIP.contains("HTTP/1.1 400 Bad Request"))
        #expect(fleet.projectors.isEmpty)

        let badPort = await sendPOST("{\"ip\":\"10.0.0.1\",\"port\":99999}")
        #expect(badPort.contains("HTTP/1.1 400 Bad Request"))
        #expect(fleet.projectors.isEmpty)

        let zeroPort = await sendPOST("{\"ip\":\"10.0.0.1\",\"port\":0}")
        #expect(zeroPort.contains("HTTP/1.1 400 Bad Request"))
        #expect(fleet.projectors.isEmpty)
    }

    @Test("mergeDiscoveredProjector preserves known inputs when re-discovered as authRequired")
    func mergeDiscoveredAuthRequiredPreservesKnownInputs() {
        let fleet = FleetController(startServices: false, persistEnabled: false)
        let customInputs = [PJLinkInput(code: "31", customName: "HDMI 1"), PJLinkInput(code: "34", customName: "12G-SDI")]
        let existing = Projector(ip: "10.0.0.21", connectionState: .online, availableInputs: customInputs)
        fleet.projectors = [existing]

        let rediscovered = Projector(ip: "10.0.0.21", connectionState: .authRequired, requiresAuth: true)
        fleet.mergeDiscoveredProjector(rediscovered)
        #expect(fleet.projectors.count == 1)
        #expect(fleet.projectors[0].availableInputs == customInputs)
    }

    @Test("Opening an unrecognized binary file surfaces an error alert instead of silently doing nothing")
    func openInvalidBinaryFileShowsAlert() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("invalid-\(UUID().uuidString).bin")
        try Data([0xFF, 0xFE, 0x00, 0x80, 0x81]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let model = AppModel(startServices: false, persistEnabled: false)
        model.open(tmp)
        #expect(model.alert != nil)
    }

    @Test("OSC lens steps accepts floating-point arguments like 3.0")
    func oscLensStepsAcceptsFloat() {
        let fleet = FleetController(startServices: false, persistEnabled: false)
        fleet.projectors = [Projector(ip: "127.0.0.1", port: 4352, manufacturer: "Panasonic", modelName: "PT-RZ990")]
        fleet.handleOSCMessage(OSCCodec.Message(address: "/1/lens", arguments: [.string("up"), .float(3.0)]))
        let lastOSC = fleet.exchanges.first(where: { $0.projectorTitle == "OSC" })
        #expect(lastOSC?.rx.contains("×3") == true)
    }

    @Test("integrateSessionResult never resurrects deleted projectors and ignores stale poll epochs")
    func integrateSessionResultGuardsDeletedAndStale() {
        let fleet = FleetController(startServices: false, persistEnabled: false)
        let pj = Projector(ip: "10.0.0.50", connectionState: .online, power: .on, shutter: .open)
        fleet.projectors = [pj]

        // 1. Capture pre-command epoch, then issue blackout command (advancing epoch)
        let staleEpoch = fleet.currentEpoch(for: pj.id)
        fleet.projectors[0].shutter = .videoAndAudioMuted
        fleet.executeOnTargets([pj], commands: [.shutterClose])
        let stalePoll = PJLinkSessionResult(
            updatedProjector: Projector(id: pj.id, ip: pj.ip, connectionState: .online, power: .on, shutter: .open),
            replies: [],
            exchanges: [],
            latencyMs: 2.0
        )
        fleet.integrateSessionResult(stalePoll, expectedEpoch: staleEpoch)
        // Stale poll from before the blackout must NOT overwrite shutter back to open
        #expect(fleet.projectors[0].shutter == .videoAndAudioMuted)

        // 2. Delete the projector, then deliver an in-flight session result -> must NOT resurrect it
        fleet.removeProjectors(ids: [pj.id])
        #expect(fleet.projectors.isEmpty)
        fleet.integrateSessionResult(stalePoll)
        #expect(fleet.projectors.isEmpty)
    }

    @Test("Standby projector with muted shutter reports standby, not blackout")
    func standbyProjectorNotBlackoutBadge() {
        let standbyPJ = Projector(
            ip: "2.0.0.51",
            connectionState: .online,
            power: .standby,
            shutter: .videoAndAudioMuted
        )
        #expect(!standbyPJ.isProjectingLight)
        #expect(!standbyPJ.isOnlineShutterClosed)
    }
}
