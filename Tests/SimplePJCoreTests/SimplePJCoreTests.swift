import Darwin
import Foundation
import Testing
@testable import SimplePJCore

@Suite("PJLink Protocol & Core Tests")
struct SimplePJCoreTests {
    @Test("PJLink greeting parsing handles PJLINK 0, PJLINK 1 challenge, and PJLINK ERRA")
    func greetingParsing() {
        #expect(PJLinkGreeting.parse("PJLINK 0\r") == .noAuth)
        #expect(PJLinkGreeting.parse("PJLINK 1 498e4a67\r") == .challenge("498e4a67"))
        #expect(PJLinkGreeting.parse("PJLINK ERRA\r") == .authError)
        #expect(PJLinkGreeting.parse("HTTP/1.1 200 OK") == nil)
    }

    @Test("PJLink MD5 challenge authentication matches JBMIA specification vector")
    func md5ChallengeVector() {
        let hash = PJLinkAuth.md5Digest(challenge: "498e4a67", password: "JBMIAProjectorLink")
        #expect(hash == "5d8409bc1c3fa39749434aa3a5c38682")

        let framed = PJLinkAuth.frameCommand("%1POWR 1", challenge: "498e4a67", password: "JBMIAProjectorLink")
        #expect(framed == "5d8409bc1c3fa39749434aa3a5c38682%1POWR 1\r")
    }

    @Test("PJLinkReply parses Class 1, Class 2, and error replies")
    func replyParsing() {
        let powr = PJLinkReply.parse("%1POWR=1\r")
        #expect(powr?.pjlinkClass == 1)
        #expect(powr?.command == "POWR")
        #expect(powr?.value == "1")
        #expect(powr?.error == nil)

        let innm = PJLinkReply.parse("%2INNM=DIGITAL LINK\r")
        #expect(innm?.pjlinkClass == 2)
        #expect(innm?.command == "INNM")
        #expect(innm?.value == "DIGITAL LINK")

        let err = PJLinkReply.parse("%1INPT=ERR2\r")
        #expect(err?.error == .outOfParameter)

        let erra = PJLinkReply.parse("PJLINK ERRA\r")
        #expect(erra?.error == .authenticationFailure)
    }

    @Test("PJLinkErrorStatus parses 6-component ERST codes and reports severity")
    func errorStatusParsing() {
        let healthy = PJLinkErrorStatus(code: "000000")
        #expect(healthy.isHealthy)
        #expect(healthy.highestSeverity == .ok)
        #expect(healthy.rawCode == "000000")

        let alert = PJLinkErrorStatus(code: "012010")
        #expect(!alert.isHealthy)
        #expect(alert.fan == .ok)
        #expect(alert.lamp == .warning)
        #expect(alert.temperature == .error)
        #expect(alert.coverOpen == .ok)
        #expect(alert.filter == .warning)
        #expect(alert.other == .ok)
        #expect(alert.highestSeverity == .error)
    }

    @Test("PJLinkLamp parses single and dual-lamp responses")
    func lampParsing() {
        let single = PJLinkLamp.parseList("1420 1")
        #expect(single.count == 1)
        #expect(single.first?.hours == 1420)
        #expect(single.first?.isOn == true)

        let dual = PJLinkLamp.parseList("2140 1 2138 0")
        #expect(dual.count == 2)
        #expect(dual[0].hours == 2140 && dual[0].isOn == true)
        #expect(dual[1].hours == 2138 && dual[1].isOn == false)
    }

    @Test("Projector model extracts #tags and applies Class 1 & 2 replies")
    func projectorModelUpdates() {
        var pj = Projector(ip: "2.0.0.21", label: "Face Cour #face #cour")
        #expect(pj.cleanLabel == "Face Cour")
        #expect(pj.tags == ["#face", "#cour"])

        pj.apply(reply: PJLinkReply(pjlinkClass: 1, command: "INF1", value: "Panasonic"))
        pj.apply(reply: PJLinkReply(pjlinkClass: 1, command: "INF2", value: "PT-RZ990"))
        pj.apply(reply: PJLinkReply(pjlinkClass: 1, command: "POWR", value: "1"))
        pj.apply(reply: PJLinkReply(pjlinkClass: 1, command: "AVMT", value: "31"))
        pj.apply(reply: PJLinkReply(pjlinkClass: 1, command: "INST", value: "31 32 52"))
        pj.applyInputName(code: "52", name: "DIGITAL LINK")

        #expect(pj.hardwareTitle == "Panasonic PT-RZ990")
        #expect(pj.power == .on)
        #expect(pj.shutter == .videoAndAudioMuted)
        #expect(pj.isShutterClosed == true)
        #expect(pj.availableInputs.count == 3)
        #expect(pj.availableInputs.first(where: { $0.code == "52" })?.displayName == "DIGITAL LINK")
    }

    @Test("End-to-end TCP session against PJLinkSimulatedServer with MD5 auth & state changes")
    func simulatedServerEndToEnd() throws {
        let server = PJLinkSimulatedServer(
            config: .init(
                name: "VP-SIM",
                manufacturer: "Barco",
                modelName: "UDX-4K32",
                pjlinkClass: 2,
                serialNumber: "BC-42",
                password: "admin",
                initialPower: .standby,
                initialShutter: .videoAndAudioMuted,
                initialInput: "31",
                transitionDuration: 0
            )
        )
        let port = try server.start()
        defer { server.stop() }

        // Without password -> authRequired
        let noPwd = PJLinkClient.poll(Projector(ip: "127.0.0.1", port: port, password: "")).updatedProjector
        #expect(noPwd.connectionState == .authRequired)

        // Probe common passwords -> finds "admin"
        let cracked = PJLinkClient.probeCommonPasswords(ip: "127.0.0.1", port: port)
        #expect(cracked == "admin")

        // Poll with password -> online
        var pj = Projector(ip: "127.0.0.1", port: port, password: "admin")
        pj = PJLinkClient.poll(pj, includeIdentity: true, includeClass2: true).updatedProjector
        #expect(pj.connectionState == .online)
        #expect(pj.manufacturer == "Barco")
        #expect(pj.serialNumber == "BC-42")
        #expect(pj.power == .standby)
        #expect(pj.isShutterClosed == true)

        // Power On + Open Shutter + Switch Input + Freeze
        pj = try PJLinkClient.executeBatch([.powerOn, .shutterOpen, .inputSelect("33"), .freeze(true)], on: pj).updatedProjector
        pj = PJLinkClient.poll(pj, includeIdentity: false, includeClass2: true).updatedProjector
        #expect(pj.power == .on)
        #expect(pj.isShutterClosed == false)
        #expect(pj.currentInput == "33")
        #expect(pj.freeze == true)
    }

    @Test("OSCCodec round-trips messages with int, float, string, and bool arguments")
    func oscCodecRoundTrip() {
        let msg = OSCCodec.Message(
            address: "/simplepj/group/face/shutter",
            arguments: [.int(1), .string("HDMI 1"), .bool(true)]
        )
        let encoded = OSCCodec.encode(msg)
        let decoded = OSCCodec.decode(encoded)
        #expect(decoded == [msg])
    }

    @Test("FleetDocument & FleetExporter serialize and format projectors")
    func fleetSerializationAndExport() throws {
        let pj = Projector(ip: "192.168.1.21", label: "Face Cour #face", manufacturer: "Panasonic", modelName: "PT-RZ990")
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)
        let doc = FleetDocument(createdAt: fixedDate, showTitle: "Spectacle", scanRange: "192.168.1.0/24", projectors: [pj])
        let data = try doc.encodeJSON()
        let restored = try FleetDocument.decodeJSON(data)
        #expect(restored == doc)

        let txt = FleetExporter.render([pj], format: .txt, showTitle: "Spectacle")
        #expect(txt.contains("Face Cour"))
        #expect(txt.contains("Panasonic PT-RZ990"))
    }

    @Test("ProjectorManagerImporter parses projs array and plist data")
    func projectorManagerImporterParsing() throws {
        let projs: [[String]] = [
            ["10.0.0.2", ""],
            ["10.0.0.3", "panasonic"],
            ["172.16.1.218", ""],
            ["10.0.0.2", "duplicate"],
        ]
        let entries = ProjectorManagerImporter.parseProjsObject(projs)
        #expect(entries.count == 3)
        #expect(entries[0] == .init(ip: "10.0.0.2", password: ""))
        #expect(entries[1] == .init(ip: "10.0.0.3", password: "panasonic"))
        #expect(entries[2] == .init(ip: "172.16.1.218", password: ""))

        let plistDict: [String: Any] = ["autoOnOff": 0, "projs": projs]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .binary, options: 0)
        let fromData = ProjectorManagerImporter.parsePlistData(plistData)
        #expect(fromData == entries)
    }

    @Test("SimpleUpdater compares semantic versions and parses manifest & GitHub releases")
    func simpleUpdaterVersionAndFeedParsing() throws {
        #expect(SimpleUpdater.isNewer(candidateVersion: "1.1.0", thanVersion: "1.0.0"))
        #expect(SimpleUpdater.isNewer(candidateVersion: "v1.0.2", thanVersion: "1.0.1"))
        #expect(!SimpleUpdater.isNewer(candidateVersion: "1.0.0", thanVersion: "1.0.0"))
        #expect(SimpleUpdater.isNewer(candidateVersion: "1.0.0", candidateBuild: 5, thanVersion: "1.0.0", currentBuild: 4))

        let familyJSON = """
        {
          "net.cieadrienm.simplepj": {
            "version": "1.2.0",
            "build": 15,
            "url": "https://example.com/SimplePJ-1.2.0.zip",
            "sha256": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "notes_fr": "Nouveautés plateau",
            "notes_en": "Stage improvements"
          }
        }
        """.data(using: .utf8)!
        let parsedManifest = try SimpleUpdater.parseRelease(from: familyJSON, bundleID: "net.cieadrienm.simplepj", appName: "SimplePJ")
        #expect(parsedManifest.version == "1.2.0")
        #expect(parsedManifest.build == 15)
        #expect(parsedManifest.sha256 == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let githubJSON = """
        {
          "tag_name": "v1.3.0",
          "body": "Release notes\\nSHA256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
          "assets": [
            {
              "name": "SimplePJ-1.3.0.zip",
              "browser_download_url": "https://github.com/cieadrienm/SimplePJ/releases/download/v1.3.0/SimplePJ-1.3.0.zip"
            }
          ]
        }
        """.data(using: .utf8)!
        let parsedGitHub = try SimpleUpdater.parseRelease(from: githubJSON, bundleID: "net.cieadrienm.simplepj", appName: "SimplePJ")
        #expect(parsedGitHub.version == "1.3.0")
        #expect(parsedGitHub.sha256 == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(SimpleUpdater.sha256Hex(of: Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test("Optoma ProScene ZU920ST test pattern and motorized lens control")
    func optomaProSceneTestPatternAndLensControl() throws {
        #expect(OptomaTestPattern.parse("white-grid") == .whiteGrid)
        #expect(OptomaTestPattern.parse("green-grid") == .greenGrid)
        #expect(OptomaTestPattern.parse("magenta-grid") == .magentaGrid)
        #expect(OptomaTestPattern.parse("off") == .off)
        #expect(OptomaTestPattern.whiteGrid.rs232Command == "~00195 1")
        #expect(OptomaLensAction.parse("up") == .shiftUp)
        #expect(OptomaLensAction.parse("focus+") == .focusPlus)
        #expect(OptomaLensAction.parse("zoom-") == .zoomMinus)

        let sim = PJLinkSimulatedServer(
            config: .init(name: "VP-ZU920ST", manufacturer: "Optoma", modelName: "ZU920ST")
        )
        let port = try sim.start()
        defer { sim.stop() }

        let pj = Projector(
            ip: "127.0.0.1",
            port: port,
            isSimulated: true,
            manufacturer: "Optoma",
            modelName: "ZU920ST"
        )
        #expect(pj.isOptoma)

        let patRes = OptomaClient.setTestPattern(.whiteGrid, on: pj)
        #expect(patRes.ok)
        #expect(!patRes.exchange.isError)

        let lensRes = OptomaClient.triggerLens(.shiftUp, steps: 2, on: pj)
        #expect(lensRes.ok)
        #expect(!lensRes.exchange.isError)

        // Epson EB-L1755U + ELPLU03S
        let epsonPJ = Projector(
            ip: "127.0.0.1",
            port: port,
            notes: "Optique courte ELPLU03S (0.65–0.78:1)",
            isSimulated: true,
            manufacturer: "EPSON",
            modelName: "EB-L1755U"
        )
        #expect(epsonPJ.isEpson)
        #expect(epsonPJ.supportsExtendedOptics)
        #expect(OptomaLensAction.shiftUp.epsonESCVPCommands == ["LENS INC"])
        #expect(OptomaLensAction.shiftLeft.epsonESCVPCommands == ["HLENS DEC"])
        #expect(OptomaLensAction.distortionPlus.epsonESCVPCommands == ["DISTORTION INC"])
        #expect(OptomaLensAction.lensCenter.epsonESCVPCommands == ["LENS 512", "HLENS 512"])

        let epsonGridRes = OptomaClient.setTestPattern(.whiteGrid, on: epsonPJ)
        #expect(epsonGridRes.ok)
        #expect(epsonGridRes.exchange.tx.contains("EPSON POPPAT 01"))

        let epsonDistRes = OptomaClient.triggerLens(.distortionPlus, steps: 2, on: epsonPJ)
        #expect(epsonDistRes.ok)
        #expect(epsonDistRes.exchange.tx.contains("EPSON DISTORTION INC"))

        // Panasonic PT-RZ990 / PT-RQ22K (NTCONTROL :1024)
        let panaPJ = Projector(
            ip: "127.0.0.1",
            port: port,
            isSimulated: true,
            manufacturer: "Panasonic",
            modelName: "PT-RZ990"
        )
        #expect(panaPJ.isPanasonic)
        #expect(panaPJ.supportsExtendedOptics)
        #expect(OptomaTestPattern.whiteGrid.panasonicNTCommand == "00OTS:07")
        #expect(OptomaLensAction.shiftUp.panasonicNTCommand(fast: false) == "00VXX:LNSI2=+00001")
        #expect(OptomaLensAction.shiftUp.panasonicNTCommand(fast: true) == "00VXX:LNSI2=+00010")
        #expect(OptomaLensAction.lensCenter.panasonicNTCommand() == "00VXX:LNSI1=+00001")

        let panaGridRes = OptomaClient.setTestPattern(.whiteGrid, on: panaPJ)
        #expect(panaGridRes.ok)
        #expect(panaGridRes.exchange.tx.contains("PANA 00OTS:07"))

        let panaShiftRes = OptomaClient.triggerLens(.shiftRight, steps: 3, on: panaPJ)
        #expect(panaShiftRes.ok)
        #expect(panaShiftRes.exchange.tx.contains("PANA 00VXX:LNSI3=+00010"))
    }

    @Test("PJLinkClient does not optimistically overwrite state or clear lastError on protocol error replies")
    func executeBatchRespectsErrorReplies() throws {
        let server = PJLinkSimulatedServer(
            config: .init(
                name: "VP-CL1",
                manufacturer: "Panasonic",
                modelName: "PT-RZ990",
                pjlinkClass: 1,
                initialPower: .on,
                initialShutter: .open,
                initialInput: "31",
                transitionDuration: 0
            )
        )
        let port = try server.start()
        defer { server.stop() }

        let pj = Projector(ip: "127.0.0.1", port: port, currentInput: "31")
        // Input "99" is invalid (ERR2); Class 1 projector rejects FREZ (ERR1)
        let res = try PJLinkClient.executeBatch([.inputSelect("99"), .freeze(true)], on: pj)
        #expect(res.updatedProjector.currentInput == "31")
        #expect(res.updatedProjector.freeze == false)
        #expect(res.updatedProjector.lastError != nil)
    }

    @Test("Independent AVMT video and audio mute preserve the other channel")
    func independentVideoAndAudioMute() throws {
        let server = PJLinkSimulatedServer(
            config: .init(
                name: "VP-AVMT",
                initialPower: .on,
                initialShutter: .videoAndAudioMuted,
                transitionDuration: 0
            )
        )
        let port = try server.start()
        defer { server.stop() }

        var pj = Projector(ip: "127.0.0.1", port: port, shutter: .videoAndAudioMuted)
        // Unmuting video only (AVMT 10) must leave audio muted
        pj = try PJLinkClient.execute(.shutterVideoMute(false), on: pj).updatedProjector
        #expect(pj.shutter == .audioMuted)
        pj = PJLinkClient.poll(pj, includeIdentity: false, includeClass2: false).updatedProjector
        #expect(pj.shutter == .audioMuted)

        // Muting video again (AVMT 11) while audio is muted -> videoAndAudioMuted
        pj = try PJLinkClient.execute(.shutterVideoMute(true), on: pj).updatedProjector
        #expect(pj.shutter == .videoAndAudioMuted)

        // Unmuting audio only (AVMT 20) while video is muted -> videoMuted
        pj = try PJLinkClient.execute(.shutterAudioMute(false), on: pj).updatedProjector
        #expect(pj.shutter == .videoMuted)
        pj = PJLinkClient.poll(pj, includeIdentity: false, includeClass2: false).updatedProjector
        #expect(pj.shutter == .videoMuted)
    }

    @Test("IRES=0 clears inputResolution to nil instead of storing hardcoded French text")
    func iresNoSignalClearsResolution() {
        var pj = Projector(ip: "2.0.0.51", inputResolution: "1920x1080")
        pj.apply(reply: PJLinkReply(pjlinkClass: 2, command: "IRES", value: "0"))
        #expect(pj.inputResolution == nil)
    }

    @Test("OSCCodec rejects NaN/Inf bool coercion and truncated NUL-less strings")
    func oscValueRejectsNonFiniteFloatAndTruncatedString() {
        #expect(OSCCodec.Value.float(.nan).boolValue == nil)
        #expect(OSCCodec.Value.float(.infinity).boolValue == nil)
        #expect(OSCCodec.Value.float(-.infinity).boolValue == nil)
        #expect(OSCCodec.Value.float(1.0).boolValue == true)
        #expect(OSCCodec.Value.float(0.0).boolValue == false)
        #expect(OSCCodec.decode(Data("/truncated".utf8)).isEmpty)
    }

    @Test("SimpleUpdater compares SemVer pre-release versions properly and builds atomic rollback swap script")
    func simpleUpdaterPreReleaseSemVer() {
        #expect(SimpleUpdater.isNewer(candidateVersion: "1.2.0", thanVersion: "1.2.0-beta.1"))
        #expect(!SimpleUpdater.isNewer(candidateVersion: "1.2.0-beta.1", thanVersion: "1.2.0"))
        #expect(SimpleUpdater.isNewer(candidateVersion: "1.2.0-beta.2", thanVersion: "1.2.0-beta.1"))

        let script = SimpleUpdater.makeSwapScript()
        #expect(script.contains("set -eu"))
        #expect(script.contains("kill -0 \"$PID\""))
        #expect(script.contains("STAGED=\"${DEST}.new\""))
        #expect(script.contains("BACKUP=\"${DEST}.bak\""))
        #expect(script.contains("mv \"$BACKUP\" \"$DEST\""))
    }

    @Test("executeBatch preserves authoritative query reply over earlier optimistic command")
    func executeBatchPreservesAuthoritativeQueryReply() throws {
        // Custom loopback server: replies %1AVMT=OK to AVMT 31, then %1AVMT=11 (video-only mute) to AVMT ?
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &len)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)

        let served = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { served.signal() }
            var caddr = sockaddr_in()
            var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clen)
                }
            }
            guard cfd >= 0 else { return }
            defer { Darwin.close(cfd) }
            let greet = Array("PJLINK 0\r".utf8)
            _ = greet.withUnsafeBytes { Darwin.send(cfd, $0.baseAddress!, greet.count, 0) }
            var buf = [UInt8](repeating: 0, count: 256)
            for _ in 0..<2 {
                let n = Darwin.recv(cfd, &buf, buf.count, 0)
                guard n > 0 else { break }
                let req = String(decoding: buf[0..<n], as: UTF8.self)
                let reply = req.contains("?") ? "%1AVMT=11\r" : "%1AVMT=OK\r"
                let rbytes = Array(reply.utf8)
                _ = rbytes.withUnsafeBytes { Darwin.send(cfd, $0.baseAddress!, rbytes.count, 0) }
            }
        }

        let pj = Projector(ip: "127.0.0.1", port: port, power: .on, shutter: .open)
        let res = try PJLinkClient.executeBatch([.shutterClose, .shutterQuery], on: pj)
        _ = served.wait(timeout: .now() + 2)
        #expect(res.updatedProjector.shutter == .videoMuted)
    }

    @Test("Epson ESC/VP.net rejects missing/bad handshake and ERR command replies")
    func epsonESCVPNetRejectsInvalidHandshakeAndErrReply() throws {
        func startSingleShotServer(handler: @escaping @Sendable (Int32) -> Void) throws -> (Int32, UInt16) {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            _ = Darwin.listen(fd, 4)
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            let port = UInt16(bigEndian: bound.sin_port)
            DispatchQueue.global().async {
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(fd, $0, &clen)
                    }
                }
                if cfd >= 0 {
                    handler(cfd)
                    Darwin.close(cfd)
                }
            }
            return (fd, port)
        }

        // Case A: server sends truncated/garbage handshake (not 16-byte ESC/VP.net OK)
        let (fd1, port1) = try startSingleShotServer { cfd in
            var buf = [UInt8](repeating: 0, count: 64)
            _ = Darwin.recv(cfd, &buf, buf.count, 0)
            let garbage = Array("HTTP/1.1 400\r\n".utf8)
            _ = garbage.withUnsafeBytes { Darwin.send(cfd, $0.baseAddress!, garbage.count, 0) }
        }
        defer { Darwin.close(fd1) }
        #expect(OptomaClient.sendEpsonESCVPNet(ip: "127.0.0.1", port: port1, commands: ["LENS INC"], timeout: 0.5) == nil)

        // Case B: valid ESC/VP.net handshake (byte 14 == 0x20), but command replies ERR
        let (fd2, port2) = try startSingleShotServer { cfd in
            var buf = [UInt8](repeating: 0, count: 64)
            _ = Darwin.recv(cfd, &buf, buf.count, 0)
            let okHS: [UInt8] = Array("ESC/VP.net".utf8) + [0x10, 0x03, 0x00, 0x00, 0x20, 0x00]
            _ = okHS.withUnsafeBytes { Darwin.send(cfd, $0.baseAddress!, okHS.count, 0) }
            _ = Darwin.recv(cfd, &buf, buf.count, 0)
            let errReply = Array("ERR\r:".utf8)
            _ = errReply.withUnsafeBytes { Darwin.send(cfd, $0.baseAddress!, errReply.count, 0) }
        }
        defer { Darwin.close(fd2) }
        #expect(OptomaClient.sendEpsonESCVPNet(ip: "127.0.0.1", port: port2, commands: ["BOGUS"], timeout: 0.5) == nil)
    }

    @Test("PJLinkGreeting parses case-insensitively while preserving challenge case and CSV escapes CR")
    func greetingCaseAndCSVEscape() {
        #expect(PJLinkGreeting.parse("pjlink 1 AbCdEf01 \r\n") == .challenge("AbCdEf01"))
        #expect(PJLinkGreeting.parse("pjlink 0\r\n") == .noAuth)
        #expect(PJLinkGreeting.parse("pjlink erra\r\n") == .authError)

        let pj = Projector(ip: "2.0.0.10", label: "Face", notes: "Line1\rLine2")
        let csv = FleetExporter.render([pj], format: .csv)
        #expect(csv.contains("\"Line1\rLine2\""))
    }

    @Test("SimpleUpdater runProcess drains >64KB stderr without pipe deadlock and rejects missing binaries cleanly")
    func simpleUpdaterRunProcessNoPipeDeadlock() throws {
        // >128 KB written to stderr would permanently deadlock if waitUntilExit() ran before pipe drain.
        try SimpleUpdater.runProcess("/bin/sh", arguments: ["-c", "head -c 131072 /dev/zero | tr '\\0' 'A' >&2"])
        #expect(throws: Error.self) {
            try SimpleUpdater.runProcess("/nonexistent/simplepj-test-binary", arguments: [])
        }
    }
}
