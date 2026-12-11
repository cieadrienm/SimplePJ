import Darwin
import Foundation
import Observation
import SimplePJCore

/// Automatic background polling cadence.
enum PollInterval: Int, CaseIterable, Identifiable, Codable, Sendable {
    case off = 0
    case twoSeconds = 2
    case fiveSeconds = 5
    case tenSeconds = 10
    case thirtySeconds = 30

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return L("Manuel", "Manual")
        case .twoSeconds: return L("Toutes les 2 s", "Every 2 s")
        case .fiveSeconds: return L("Toutes les 5 s", "Every 5 s")
        case .tenSeconds: return L("Toutes les 10 s", "Every 10 s")
        case .thirtySeconds: return L("Toutes les 30 s", "Every 30 s")
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return L("Manuel", "Manual")
        case .twoSeconds: return "2 s"
        case .fiveSeconds: return "5 s"
        case .tenSeconds: return "10 s"
        case .thirtySeconds: return "30 s"
        }
    }
}

/// Sidebar filter categories.
enum SidebarFilter: Hashable, Sendable {
    case all
    case projecting
    case shutterClosed
    case standby
    case alerts
    case offline
    case tag(String)

    var title: String {
        switch self {
        case .all: return L("Tous les projecteurs", "All Projectors")
        case .projecting: return L("En projection (On + Ouvert)", "Projecting (On + Open)")
        case .shutterClosed: return L("Volet fermé (Noir)", "Shutter Closed (Blackout)")
        case .standby: return L("En veille / Chauffe", "Standby / Warm-up")
        case .alerts: return L("Alertes & Mots de passe", "Alerts & Passwords")
        case .offline: return L("Hors ligne", "Offline")
        case .tag(let t): return L("Groupe \(t)", "Group \(t)")
        }
    }
}

/// Table sort column.
enum ProjectorSortColumn: String, CaseIterable, Sendable {
    case status
    case name
    case ip
    case model
    case power
    case shutter
    case input
    case lamp
    case latency
}

/// A saved network CIDR / range favorite.
struct SavedRange: Identifiable, Hashable, Codable, Sendable {
    var id: String { range }
    var range: String
    var name: String?

    var displayTitle: String {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return range
    }
}

/// Central controller for the PJLink projector fleet, network discovery, polling, simulator, OSC & HTTP.
@Observable
@MainActor
final class FleetController {
    var projectors: [Projector] = []
    var selection: Set<UUID> = []
    var sidebarFilter: SidebarFilter = .all
    var searchQuery: String = ""
    var sortColumn: ProjectorSortColumn = .ip
    var sortAscending: Bool = true

    // Discovery state
    var rangeInput: String = ""
    var savedRanges: [SavedRange] = []
    var isScanning: Bool = false
    var scanProgress: Double = 0
    var scannedCount: Int = 0
    var scanTotalCount: Int = 0
    var lastScanDuration: TimeInterval? = nil

    // Polling & Telemetry
    var pollInterval: PollInterval = .fiveSeconds {
        didSet {
            savePreferences()
            reschedulePollTimer()
        }
    }
    var exchanges: [PJLinkExchange] = []
    var statusMessage: String = L("Prêt", "Ready")
    var lastError: String? = nil
    var lastOSCMessage: String? = nil

    // Simulator & External servers
    let demoRig = PJLinkDemoRig()
    var isDemoRigActive: Bool = false
    private(set) var oscServer: OSCUDPServer?
    private(set) var httpPort: UInt16 = kSimplePJDefaultHTTPPort
    private let httpListenFDBox = LockBox<Int32>(-1)
    private let oscServerBox = LockBox<OSCUDPServer?>(nil)
    private let pollTimerBox = LockBox<Timer?>(nil)
    private var cancelScanFlag = LockBox(false)
    private let defaultsPrefix = "net.cieadrienm.simplepj."
    private let persistEnabled: Bool

    // Cached system state so SwiftUI body never calls getifaddrs() or plist disk I/O per render
    var cachedInterfaces: [NetworkInterface] = []
    var cachedProjectorManagerCount: Int = 0

    // Concurrency & 24h longevity guards
    private var inFlightPollIDs: Set<UUID> = []
    private var projectorEpoch: [UUID: UInt64] = [:]
    private var lastSavedFleetData: Data? = nil

    init(startServices: Bool = true, persistEnabled: Bool = true) {
        self.persistEnabled = persistEnabled
        let interfaces = NetworkInterface.scannableInterfaces()
        self.cachedInterfaces = interfaces
        if let iface = interfaces.first {
            self.rangeInput = iface.cidr
        } else {
            self.rangeInput = "192.168.1.0/24"
        }

        if persistEnabled {
            loadPersistedState()
            refreshProjectorManagerCountAsync()
        }

        if startServices {
            startOSCServer()
            startHTTPServer()
            reschedulePollTimer()
            if !projectors.isEmpty {
                refreshAll()
            }
        }
    }

    deinit {
        pollTimerBox.get()?.invalidate()
        pollTimerBox.set(nil)
        oscServerBox.get()?.stop()
        oscServerBox.set(nil)
        let fd = httpListenFDBox.get()
        if fd >= 0 {
            httpListenFDBox.set(-1)
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        demoRig.stopAll()
    }

    func refreshInterfaces() {
        cachedInterfaces = NetworkInterface.scannableInterfaces()
    }

    private func refreshProjectorManagerCountAsync() {
        Task.detached(priority: .utility) {
            let count = ProjectorManagerImporter.readPreferencesEntries().count
            await MainActor.run { [weak self] in
                self?.cachedProjectorManagerCount = count
            }
        }
    }

    // MARK: - Computed Views of the Fleet

    var visibleProjectors: [Projector] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = projectors.filter { pj in
            switch sidebarFilter {
            case .all:
                break
            case .projecting:
                guard pj.isProjectingLight else { return false }
            case .shutterClosed:
                guard pj.connectionState == .online && pj.power == .on && pj.isShutterClosed else { return false }
            case .standby:
                guard pj.power == .standby || pj.power.isTransitioning else { return false }
            case .alerts:
                guard !pj.errors.isHealthy || pj.connectionState == .authRequired || pj.lastError != nil else { return false }
            case .offline:
                guard pj.connectionState == .offline else { return false }
            case .tag(let tag):
                guard pj.tags.contains(tag.lowercased()) else { return false }
            }

            guard !q.isEmpty else { return true }
            let haystack = [
                pj.displayTitle,
                pj.ip,
                pj.endpointLabel,
                pj.mac ?? "",
                pj.manufacturer ?? "",
                pj.modelName ?? "",
                pj.pjlinkName ?? "",
                pj.serialNumber ?? "",
                pj.currentInputDisplayName,
                pj.notes ?? "",
                pj.tags.joined(separator: " "),
            ].joined(separator: " ").lowercased()
            return haystack.contains(q)
        }

        return filtered.sorted { a, b in
            let asc = sortAscending
            switch sortColumn {
            case .status:
                let sa = statusRank(a), sb = statusRank(b)
                if sa != sb { return asc ? sa < sb : sa > sb }
            case .name:
                let cmp = a.displayTitle.localizedStandardCompare(b.displayTitle)
                if cmp != .orderedSame { return asc ? cmp == .orderedAscending : cmp == .orderedDescending }
            case .ip:
                let ia = IPv4Range.uint32(from: a.ip) ?? 0
                let ib = IPv4Range.uint32(from: b.ip) ?? 0
                if ia != ib { return asc ? ia < ib : ia > ib }
                if a.port != b.port { return asc ? a.port < b.port : a.port > b.port }
            case .model:
                let cmp = a.hardwareTitle.localizedStandardCompare(b.hardwareTitle)
                if cmp != .orderedSame { return asc ? cmp == .orderedAscending : cmp == .orderedDescending }
            case .power:
                if a.power.rawValue != b.power.rawValue { return asc ? a.power.rawValue < b.power.rawValue : a.power.rawValue > b.power.rawValue }
            case .shutter:
                if a.isShutterClosed != b.isShutterClosed { return asc ? !a.isShutterClosed : a.isShutterClosed }
            case .input:
                if a.currentInput != b.currentInput { return asc ? a.currentInput < b.currentInput : a.currentInput > b.currentInput }
            case .lamp:
                let la = a.maxLampHours ?? -1, lb = b.maxLampHours ?? -1
                if la != lb { return asc ? la < lb : la > lb }
            case .latency:
                let la = a.latencyMs ?? 99999, lb = b.latencyMs ?? 99999
                if la != lb { return asc ? la < lb : la > lb }
            }
            return (IPv4Range.uint32(from: a.ip) ?? 0, a.port) < (IPv4Range.uint32(from: b.ip) ?? 0, b.port)
        }
    }

    var selectedProjectors: [Projector] {
        projectors.filter { selection.contains($0.id) }
    }

    /// Targets for master bar actions: selected projectors if any, otherwise all visible projectors.
    var activeTargets: [Projector] {
        if !selection.isEmpty {
            return selectedProjectors
        }
        return visibleProjectors
    }

    var activeTargetsScopeLabel: String {
        if !selection.isEmpty {
            return L(Format.count(selection.count, "sélectionné"), "\(selection.count) selected")
        }
        if case .tag(let t) = sidebarFilter {
            return L("Groupe \(t) (\(visibleProjectors.count))", "Group \(t) (\(visibleProjectors.count))")
        }
        if sidebarFilter != .all || !searchQuery.isEmpty {
            return L("Vue filtrée (\(visibleProjectors.count))", "Filtered (\(visibleProjectors.count))")
        }
        return L("Tout le parc (\(projectors.count))", "All Fleet (\(projectors.count))")
    }

    var allTags: [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for pj in projectors {
            for tag in pj.tags {
                counts[tag, default: 0] += 1
            }
        }
        return counts.map { ($0.key, $0.value) }.sorted { $0.tag < $1.tag }
    }

    /// Union of inputs across the given projectors for quick group switching.
    func commonInputs(for targets: [Projector]) -> [PJLinkInput] {
        guard let first = targets.first else { return PJLinkInput.standardDefaults }
        if targets.count == 1 { return first.availableInputs }
        var seen: Set<String> = []
        var list: [PJLinkInput] = []
        for pj in targets {
            for inp in pj.availableInputs where seen.insert(inp.code).inserted {
                list.append(inp)
            }
        }
        return list.isEmpty ? PJLinkInput.standardDefaults : list
    }

    /// Common inputs across `activeTargets` for quick group switching.
    var commonInputsForActiveTargets: [PJLinkInput] {
        commonInputs(for: activeTargets)
    }

    /// Common inputs across all projectors in the fleet (for `StageMasterBar`).
    var commonInputsForAllProjectors: [PJLinkInput] {
        commonInputs(for: projectors)
    }

    /// Common inputs across `selectedProjectors` (for multi-selection inspector).
    var commonInputsForSelectedProjectors: [PJLinkInput] {
        commonInputs(for: selectedProjectors)
    }

    var onlineCount: Int { projectors.filter { $0.connectionState == .online }.count }
    var projectingCount: Int { projectors.filter(\.isProjectingLight).count }
    var shutterClosedCount: Int { projectors.filter { $0.connectionState == .online && $0.power == .on && $0.isShutterClosed }.count }
    var standbyCount: Int { projectors.filter { $0.power == .standby || $0.power.isTransitioning }.count }
    var alertCount: Int { projectors.filter { !$0.errors.isHealthy || $0.connectionState == .authRequired }.count }

    private func statusRank(_ pj: Projector) -> Int {
        switch pj.connectionState {
        case .online:
            if pj.isProjectingLight { return 0 }
            if pj.isOnlineShutterClosed { return 1 }
            return 2
        case .polling: return 3
        case .authRequired: return 4
        case .unknown: return 5
        case .offline: return 6
        }
    }

    // MARK: - PJLink Commands & Batch Actions

    func setShutter(closed: Bool, on targets: [Projector]? = nil) {
        let list = targets ?? activeTargets
        guard !list.isEmpty else { return }
        let cmd: PJLinkCommand = closed ? .shutterClose : .shutterOpen
        let verb = closed ? L("Volet fermé (Noir)", "Shutter closed (Blackout)") : L("Volet ouvert", "Shutter open")
        statusMessage = "\(verb) → \(Format.count(list.count, L("projecteur", "projector")))…"
        executeOnTargets(list, commands: [cmd, .shutterQuery])
    }

    func setVideoMute(_ muted: Bool, on projector: Projector) {
        setVideoMute(muted, on: [projector])
    }

    func setVideoMute(_ muted: Bool, on targets: [Projector]) {
        guard !targets.isEmpty else { return }
        executeOnTargets(targets, commands: [.shutterVideoMute(muted), .shutterQuery])
    }

    func setAudioMute(_ muted: Bool, on projector: Projector) {
        setAudioMute(muted, on: [projector])
    }

    func setAudioMute(_ muted: Bool, on targets: [Projector]) {
        guard !targets.isEmpty else { return }
        executeOnTargets(targets, commands: [.shutterAudioMute(muted), .shutterQuery])
    }

    func setPower(on: Bool, on targets: [Projector]? = nil) {
        let list = targets ?? activeTargets
        guard !list.isEmpty else { return }
        let targetIDs = Set(list.map(\.id))
        let cmd: PJLinkCommand = on ? .powerOn : .powerOff
        let verb = on ? L("Allumage", "Power On") : L("Mise en veille", "Standby")
        statusMessage = "\(verb) → \(Format.count(list.count, L("projecteur", "projector")))…"
        executeOnTargets(list, commands: [cmd, .powerQuery])
        // Schedule a follow-up poll 1.1s later using fresh projector structs (ignoring any deleted since).
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            guard let self else { return }
            let fresh = self.projectors.filter { targetIDs.contains($0.id) }
            if !fresh.isEmpty {
                self.refresh(fresh, includeIdentity: false)
            }
        }
    }

    func setFreeze(_ freeze: Bool, on targets: [Projector]? = nil) {
        let list = targets ?? activeTargets
        guard !list.isEmpty else { return }
        let cmd: PJLinkCommand = .freeze(freeze)
        statusMessage = (freeze ? L("Gel d'image activé", "Freeze enabled") : L("Gel d'image désactivé", "Freeze disabled")) + " → \(Format.count(list.count, L("projecteur", "projector")))"
        executeOnTargets(list, commands: [cmd, .freezeQuery])
    }

    func setInput(_ code: String, on targets: [Projector]? = nil) {
        let list = targets ?? activeTargets
        guard !list.isEmpty else { return }
        statusMessage = L("Entrée \(code)", "Input \(code)") + " → \(Format.count(list.count, L("projecteur", "projector")))…"
        executeOnTargets(list, commands: [.inputSelect(code), .inputQuery])
    }

    func sendRawCommand(_ raw: String, to projector: Projector) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        executeOnTargets([projector], commands: [.raw(trimmed)])
    }

    // MARK: - Optoma ProScene (ZU920ST) & Epson Pro L (EB-L1755U + ELPLU03/03S) Test Pattern & Motorized Lens Control

    func setTestPattern(_ pattern: OptomaTestPattern, on targets: [Projector]? = nil) {
        let list = targets ?? activeTargets
        guard !list.isEmpty else { return }
        statusMessage = L("Mire : \(pattern.label)", "Test Pattern: \(pattern.label)") + " → \(Format.count(list.count, L("projecteur", "projector")))…"
        for target in list {
            let previousPattern = target.testPattern
            if let idx = projectors.firstIndex(where: { $0.id == target.id }) {
                projectors[idx].testPattern = pattern
            }
            Task.detached(priority: .userInitiated) {
                let res = OptomaClient.setTestPattern(pattern, on: target)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.exchanges.append(res.exchange)
                    if self.exchanges.count > 400 {
                        self.exchanges.removeFirst(self.exchanges.count - 400)
                    }
                    if res.ok {
                        self.statusMessage = L("Mire « \(pattern.label) » appliquée sur \(target.displayTitle) (\(res.transport))", "Pattern \"\(pattern.label)\" applied on \(target.displayTitle) (\(res.transport))")
                    } else {
                        if let idx = self.projectors.firstIndex(where: { $0.id == target.id }),
                           self.projectors[idx].testPattern == pattern {
                            self.projectors[idx].testPattern = previousPattern
                        }
                        self.statusMessage = L("Échec mire sur \(target.displayTitle) — vérifier NTCONTROL :1024, ESC/VP.net :3629, Telnet :23 ou HTTP :80", "Pattern failed on \(target.displayTitle) — check NTCONTROL :1024, ESC/VP.net :3629, Telnet :23, or HTTP :80")
                    }
                    self.saveFleet()
                }
            }
        }
    }

    func triggerLens(_ action: OptomaLensAction, steps: Int = 1, on targets: [Projector]? = nil) {
        let list = targets ?? activeTargets
        guard !list.isEmpty else { return }
        let clampedSteps = max(1, min(10, steps))
        let suffix = clampedSteps > 1 ? " ×\(clampedSteps)" : ""
        statusMessage = "\(action.label)\(suffix) → \(Format.count(list.count, L("projecteur", "projector")))…"
        for target in list {
            Task.detached(priority: .userInitiated) {
                let res = OptomaClient.triggerLens(action, steps: clampedSteps, on: target)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.exchanges.append(res.exchange)
                    if self.exchanges.count > 400 {
                        self.exchanges.removeFirst(self.exchanges.count - 400)
                    }
                    if res.ok {
                        self.statusMessage = "\(action.label)\(suffix) → \(target.displayTitle) (\(res.transport))"
                    } else {
                        self.statusMessage = L("Échec commande optique sur \(target.displayTitle) — vérifier NTCONTROL :1024, ESC/VP.net :3629, Telnet :23 ou HTTP :80", "Lens command failed on \(target.displayTitle) — check NTCONTROL :1024, ESC/VP.net :3629, Telnet :23, or HTTP :80")
                    }
                }
            }
        }
    }

    func executeOnTargets(_ targets: [Projector], commands: [PJLinkCommand]) {
        guard !targets.isEmpty else { return }
        for target in targets {
            let nextEpoch = (projectorEpoch[target.id] ?? 0) &+ 1
            projectorEpoch[target.id] = nextEpoch
            Task.detached(priority: .userInitiated) {
                let res = try? PJLinkClient.executeBatch(commands, on: target, timeout: 1.5)
                let polled = res ?? PJLinkClient.poll(target, includeIdentity: false, includeClass2: false, timeout: 1.2)
                await MainActor.run { [weak self] in
                    self?.integrateSessionResult(polled, expectedEpoch: nextEpoch)
                }
            }
        }
    }

    func refreshAll(includeIdentity: Bool = false) {
        refresh(projectors, includeIdentity: includeIdentity)
    }

    func refresh(_ targets: [Projector], includeIdentity: Bool = true) {
        guard !targets.isEmpty else { return }
        for target in targets {
            // Prevent overlapping background polls piling up on slow/offline projectors over a 24h show.
            if !includeIdentity && inFlightPollIDs.contains(target.id) {
                continue
            }
            inFlightPollIDs.insert(target.id)
            let capturedEpoch = projectorEpoch[target.id] ?? 0
            if let idx = projectors.firstIndex(where: { $0.id == target.id }), projectors[idx].connectionState == .unknown {
                projectors[idx].connectionState = .polling
            }
            Task.detached(priority: .utility) {
                let session = PJLinkClient.poll(target, includeIdentity: includeIdentity, includeClass2: true, timeout: 1.4)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.inFlightPollIDs.remove(target.id)
                    self.integrateSessionResult(session, expectedEpoch: capturedEpoch)
                }
            }
        }
    }

    func autoUnlockPassword(for projector: Projector) {
        statusMessage = L("Test des mots de passe PJLink courants sur \(projector.displayTitle)…", "Testing common PJLink passwords on \(projector.displayTitle)…")
        let ip = projector.ip
        let port = projector.port
        let id = projector.id
        Task.detached(priority: .userInitiated) {
            let found = PJLinkClient.probeCommonPasswords(ip: ip, port: port)
            await MainActor.run { [weak self] in
                guard let self, let idx = self.projectors.firstIndex(where: { $0.id == id }) else { return }
                if let pwd = found {
                    self.projectors[idx].password = pwd
                    self.statusMessage = pwd.isEmpty
                        ? L("\(self.projectors[idx].displayTitle) ne requiert pas de mot de passe", "\(self.projectors[idx].displayTitle) does not require a password")
                        : L("Mot de passe trouvé pour \(self.projectors[idx].displayTitle) : « \(pwd) »", "Password found for \(self.projectors[idx].displayTitle): \"\(pwd)\"")
                    self.saveFleet()
                    self.refresh([self.projectors[idx]], includeIdentity: true)
                } else {
                    self.statusMessage = L("Aucun mot de passe d'usine reconnu pour \(self.projectors[idx].displayTitle)", "No factory password matched for \(self.projectors[idx].displayTitle)")
                }
            }
        }
    }

    func currentEpoch(for projectorID: UUID) -> UInt64 {
        projectorEpoch[projectorID] ?? 0
    }

    func integrateSessionResult(_ result: PJLinkSessionResult, expectedEpoch: UInt64? = nil) {
        let updated = result.updatedProjector
        if !result.exchanges.isEmpty {
            exchanges.append(contentsOf: result.exchanges)
            if exchanges.count > 400 {
                exchanges.removeFirst(exchanges.count - 400)
            }
        }

        // Never resurrect a projector that was removed while a poll/command was in flight.
        guard let idx = projectors.firstIndex(where: { $0.id == updated.id })
            ?? projectors.firstIndex(where: { $0.ip == updated.ip && $0.port == updated.port }) else {
            return
        }

        // Reject stale background poll results superseded by a newer explicit command.
        let targetID = projectors[idx].id
        if let expectedEpoch, expectedEpoch < (projectorEpoch[targetID] ?? 0) {
            return
        }

        // Preserve user-editable fields if edited while network request was in flight
        var merged = updated
        merged.id = targetID
        merged.label = projectors[idx].label ?? merged.label
        merged.notes = projectors[idx].notes ?? merged.notes
        merged.testPattern = projectors[idx].testPattern ?? merged.testPattern
        if !projectors[idx].password.isEmpty && merged.password.isEmpty {
            merged.password = projectors[idx].password
        }
        // Preserve known named inputs if a poll failed/offline/authRequired
        if merged.connectionState != .online && !projectors[idx].availableInputs.isEmpty {
            merged.availableInputs = projectors[idx].availableInputs
        }
        projectors[idx] = merged
        saveFleet()
    }

    // MARK: - Network Discovery

    var canStartScan: Bool {
        !isScanning && !IPv4Range.parseEndpoints(rangeInput).isEmpty
    }

    func startDiscovery() {
        let endpoints = IPv4Range.parseEndpoints(rangeInput)
        guard !endpoints.isEmpty, !isScanning else { return }

        isScanning = true
        scanProgress = 0
        scannedCount = 0
        scanTotalCount = endpoints.count
        lastError = nil
        statusMessage = L("Recherche PJLink (:4352) sur \(Format.count(endpoints.count, "adresse"))…", "Scanning PJLink (:4352) across \(endpoints.count) address\(endpoints.count > 1 ? "es" : "")…")
        cancelScanFlag.set(false)

        var passwordMap: [String: String] = [:]
        for pj in projectors where !pj.password.isEmpty {
            passwordMap[pj.ip] = pj.password
            passwordMap["\(pj.ip):\(pj.port)"] = pj.password
        }

        let flag = cancelScanFlag
        Task.detached(priority: .userInitiated) {
            let _ = PJLinkDiscovery.scan(
                endpoints: endpoints,
                existingPasswords: passwordMap,
                shouldCancel: { flag.get() },
                onEvent: { event in
                    Task { @MainActor [weak self] in
                        self?.handleDiscoveryEvent(event)
                    }
                }
            )
        }
    }

    func stopDiscovery() {
        cancelScanFlag.set(true)
        isScanning = false
        statusMessage = L("Recherche interrompue", "Discovery stopped")
    }

    private func handleDiscoveryEvent(_ event: PJLinkDiscoveryEvent) {
        switch event {
        case .started(let total):
            scanTotalCount = total
            scannedCount = 0
            scanProgress = 0
        case .progress(let scanned, let total):
            scannedCount = scanned
            scanTotalCount = total
            scanProgress = total > 0 ? Double(scanned) / Double(total) : 0
        case .found(let discovered):
            mergeDiscoveredProjector(discovered)
        case .finished(let foundCount, let duration):
            isScanning = false
            scanProgress = 1
            lastScanDuration = duration
            let sec = String(format: "%.1f s", duration).replacingOccurrences(of: ".", with: L(",", "."))
            if foundCount == 0 {
                statusMessage = L("Aucun projecteur PJLink trouvé sur \(rangeInput) (\(sec))", "No PJLink projectors found on \(rangeInput) (\(sec))")
            } else {
                statusMessage = L("\(Format.count(foundCount, "projecteur")) découvert\(foundCount > 1 ? "s" : "") en \(sec)", "\(foundCount) projector\(foundCount > 1 ? "s" : "") discovered in \(sec)")
            }
            saveFleet()
        }
    }

    func mergeDiscoveredProjector(_ discovered: Projector) {
        if let idx = projectors.firstIndex(where: {
            ($0.ip == discovered.ip && $0.port == discovered.port) ||
            (discovered.mac != nil && $0.mac == discovered.mac)
        }) {
            var existing = projectors[idx]
            existing.ip = discovered.ip
            existing.port = discovered.port
            existing.mac = discovered.mac ?? existing.mac
            existing.pjlinkName = discovered.pjlinkName ?? existing.pjlinkName
            existing.manufacturer = discovered.manufacturer ?? existing.manufacturer
            existing.modelName = discovered.modelName ?? existing.modelName
            existing.extraInfo = discovered.extraInfo ?? existing.extraInfo
            existing.pjlinkClass = max(existing.pjlinkClass, discovered.pjlinkClass)
            existing.serialNumber = discovered.serialNumber ?? existing.serialNumber
            existing.firmwareVersion = discovered.firmwareVersion ?? existing.firmwareVersion
            existing.nativeResolution = discovered.nativeResolution ?? existing.nativeResolution
            existing.replacementLamp = discovered.replacementLamp ?? existing.replacementLamp
            existing.replacementFilter = discovered.replacementFilter ?? existing.replacementFilter
            existing.connectionState = discovered.connectionState
            existing.requiresAuth = discovered.requiresAuth
            existing.power = discovered.power
            existing.shutter = discovered.shutter
            existing.freeze = discovered.freeze
            existing.currentInput = discovered.currentInput
            if discovered.connectionState == .online && !discovered.availableInputs.isEmpty {
                existing.availableInputs = discovered.availableInputs
            }
            existing.inputResolution = discovered.inputResolution
            existing.lamps = discovered.lamps
            existing.filterHours = discovered.filterHours
            existing.errors = discovered.errors
            existing.latencyMs = discovered.latencyMs
            existing.lastSeen = discovered.lastSeen
            projectors[idx] = existing
        } else {
            projectors.append(discovered)
            if selection.isEmpty {
                selection = [discovered.id]
            }
            reschedulePollTimer()
        }
    }

    // MARK: - Fleet CRUD & Simulated Stage Rig

    @discardableResult
    func addProjector(ip: String, port: UInt16 = kPJLinkDefaultPort, label: String? = nil, password: String = "", notes: String? = nil) -> Projector {
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        if let idx = projectors.firstIndex(where: { $0.ip == cleanIP && $0.port == port }) {
            if let label, !label.isEmpty { projectors[idx].label = label }
            if !password.isEmpty { projectors[idx].password = password }
            if let notes, !notes.isEmpty { projectors[idx].notes = notes }
            let pj = projectors[idx]
            selection = [pj.id]
            saveFleet()
            reschedulePollTimer()
            refresh([pj], includeIdentity: true)
            return pj
        }
        let pj = Projector(
            ip: cleanIP,
            port: port,
            label: label?.isEmpty == true ? nil : label,
            password: password,
            notes: notes?.isEmpty == true ? nil : notes
        )
        projectors.append(pj)
        selection = [pj.id]
        saveFleet()
        reschedulePollTimer()
        refresh([pj], includeIdentity: true)
        return pj
    }

    func removeProjectors(ids: Set<UUID>) {
        projectors.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        inFlightPollIDs.subtract(ids)
        for id in ids { projectorEpoch.removeValue(forKey: id) }
        if !projectors.contains(where: \.isSimulated) && isDemoRigActive {
            demoRig.stopAll()
            isDemoRigActive = false
        }
        reschedulePollTimer()
        saveFleet()
    }

    func toggleSimulatedStageRig() {
        if isDemoRigActive {
            demoRig.stopAll()
            isDemoRigActive = false
            projectors.removeAll(where: \.isSimulated)
            selection = Set(selection.filter { id in projectors.contains(where: { $0.id == id }) })
            statusMessage = L("Simulateur de plateau arrêté", "Simulated stage rig stopped")
            reschedulePollTimer()
            saveFleet()
        } else {
            do {
                let simulated = try demoRig.startStageRig(transitionDuration: 0.8)
                projectors.removeAll(where: \.isSimulated)
                projectors.append(contentsOf: simulated)
                isDemoRigActive = true
                if let first = simulated.first {
                    selection = [first.id]
                }
                reschedulePollTimer()
                statusMessage = L("Plateau simulé actif : 4 vidéoprojecteurs PJLink Classe 2 sur 127.0.0.1", "Simulated stage rig active: 4 PJLink Class 2 projectors on 127.0.0.1")
            } catch {
                lastError = error.localizedDescription
                statusMessage = L("Impossible de démarrer le simulateur : \(error.localizedDescription)", "Could not start simulator: \(error.localizedDescription)")
            }
        }
    }

    func updateProjector(_ id: UUID, mutate: (inout Projector) -> Void) {
        guard let idx = projectors.firstIndex(where: { $0.id == id }) else { return }
        mutate(&projectors[idx])
        saveFleet()
    }

    /// Cached count of projectors found in SIGMASIX ProjectorManager preferences (`ch.sigmasix.ProjectorManager`).
    /// Never performs synchronous disk/plist I/O during SwiftUI body evaluation.
    var projectorManagerEntryCount: Int {
        cachedProjectorManagerCount
    }

    /// Imports projectors from `ch.sigmasix.ProjectorManager` preferences and polls them.
    @discardableResult
    func importFromProjectorManager() -> Int {
        let entries = ProjectorManagerImporter.readPreferencesEntries()
        cachedProjectorManagerCount = entries.count
        return importEntries(entries, sourceLabel: "ProjectorManager")
    }

    @discardableResult
    func importEntries(_ entries: [ProjectorManagerImporter.Entry], sourceLabel: String) -> Int {
        guard !entries.isEmpty else {
            statusMessage = L("Aucun vidéoprojecteur trouvé dans \(sourceLabel)", "No projectors found in \(sourceLabel)")
            return 0
        }
        var addedOrUpdated: [Projector] = []
        for entry in entries {
            if let idx = projectors.firstIndex(where: { $0.ip == entry.ip && $0.port == entry.port }) {
                if !entry.password.isEmpty && projectors[idx].password.isEmpty {
                    projectors[idx].password = entry.password
                }
                addedOrUpdated.append(projectors[idx])
            } else {
                let pj = Projector(ip: entry.ip, port: entry.port, password: entry.password)
                projectors.append(pj)
                addedOrUpdated.append(pj)
            }
        }
        if selection.isEmpty, let first = addedOrUpdated.first {
            selection = [first.id]
        }
        saveFleet()
        reschedulePollTimer()
        refresh(addedOrUpdated, includeIdentity: true)
        statusMessage = L("\(Format.count(addedOrUpdated.count, "projecteur")) importé\(addedOrUpdated.count > 1 ? "s" : "") depuis \(sourceLabel)", "\(addedOrUpdated.count) projector\(addedOrUpdated.count > 1 ? "s" : "") imported from \(sourceLabel)")
        return addedOrUpdated.count
    }

    // MARK: - Saved Ranges

    var isCurrentRangeSaved: Bool {
        savedRanges.contains { $0.range == rangeInput }
    }

    func toggleSaveCurrentRange() {
        let r = rangeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { return }
        if let idx = savedRanges.firstIndex(where: { $0.range == r }) {
            savedRanges.remove(at: idx)
        } else {
            savedRanges.append(SavedRange(range: r, name: nil))
        }
        savePreferences()
    }

    func renameSavedRange(_ range: String, to name: String?) {
        guard let idx = savedRanges.firstIndex(where: { $0.range == range }) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        savedRanges[idx].name = (trimmed?.isEmpty == false) ? trimmed : nil
        savePreferences()
    }

    func removeSavedRange(_ range: String) {
        savedRanges.removeAll { $0.range == range }
        savePreferences()
    }

    // MARK: - Persistence

    func saveFleet() {
        guard persistEnabled else { return }
        let persisted = projectors.filter { !$0.isSimulated }
        // Avoid writing unchanged fleet state to UserDefaults on every 2s/5s poll over a 24h show.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(persisted), data != lastSavedFleetData {
            lastSavedFleetData = data
            UserDefaults.standard.set(data, forKey: defaultsPrefix + "projectors")
        }
    }

    private func savePreferences() {
        guard persistEnabled else { return }
        UserDefaults.standard.set(pollInterval.rawValue, forKey: defaultsPrefix + "pollInterval")
        if let data = try? JSONEncoder().encode(savedRanges) {
            UserDefaults.standard.set(data, forKey: defaultsPrefix + "savedRanges")
        }
    }

    private func loadPersistedState() {
        let ud = UserDefaults.standard
        if let rawPoll = ud.object(forKey: defaultsPrefix + "pollInterval") as? Int,
           let interval = PollInterval(rawValue: rawPoll) {
            self.pollInterval = interval
        }
        if let data = ud.data(forKey: defaultsPrefix + "savedRanges"),
           let decoded = try? JSONDecoder().decode([SavedRange].self, from: data) {
            self.savedRanges = decoded
        }
        if let data = ud.data(forKey: defaultsPrefix + "projectors"),
           let decoded = try? JSONDecoder().decode([Projector].self, from: data) {
            self.projectors = decoded
            if let first = decoded.first {
                self.selection = [first.id]
            }
        }
    }

    // MARK: - Polling Timer

    var isPollTimerActive: Bool {
        pollTimerBox.get() != nil
    }

    func syncPollTimer() {
        reschedulePollTimer()
    }

    private func reschedulePollTimer() {
        pollTimerBox.get()?.invalidate()
        pollTimerBox.set(nil)
        // G42: keep zero timers running when idle (no projectors or manual polling)
        guard pollInterval != .off, !projectors.isEmpty else { return }
        let seconds = TimeInterval(pollInterval.rawValue)
        let timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isScanning, !self.projectors.isEmpty else { return }
                self.refresh(self.projectors, includeIdentity: false)
            }
        }
        pollTimerBox.set(timer)
    }

    // MARK: - OSC Control Server (`:9130`)

    func startOSCServer(port: UInt16? = nil) {
        oscServer?.stop()
        oscServerBox.set(nil)
        let savedPort = persistEnabled ? (UserDefaults.standard.object(forKey: defaultsPrefix + "oscInPort") as? Int).flatMap(UInt16.init) : nil
        let envPort = ProcessInfo.processInfo.environment["SIMPLEPJ_OSC_IN_PORT"].flatMap(UInt16.init)
        let targetPort = port ?? envPort ?? savedPort ?? kSimplePJDefaultOSCInPort
        if let port, persistEnabled {
            UserDefaults.standard.set(Int(port), forKey: defaultsPrefix + "oscInPort")
        }
        let server = OSCUDPServer(port: targetPort) { [weak self] message in
            Task { @MainActor [weak self] in
                self?.handleOSCMessage(message)
            }
        }
        _ = server.start()
        self.oscServer = server
        self.oscServerBox.set(server)
    }

    func handleOSCMessage(_ msg: OSCCodec.Message) {
        var parts = msg.address.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return }

        // Allow both `/simplepj/...` and ultra-short root addresses (`/shutter`, `/all/shutter`, `/1/grid`, etc.)
        if parts.first?.lowercased() == "simplepj" {
            parts.removeFirst()
        }
        guard !parts.isEmpty else { return }

        let argSummary = msg.arguments.map(\.stringValue).joined(separator: " ")
        let formattedOSC = argSummary.isEmpty ? msg.address : "\(msg.address) \(argSummary)"
        self.lastOSCMessage = formattedOSC

        if parts[0].lowercased() == "refresh" {
            recordOSCExchange(tx: formattedOSC, rx: "refresh (\(projectors.count) VP)")
            refreshAll(includeIdentity: false)
            return
        }

        let targets: [Projector]
        let action: String
        let subAction: String?

        let head = parts[0].lowercased()
        if head == "all", parts.count >= 2 {
            targets = projectors
            action = parts[1].lowercased()
            subAction = parts.count >= 3 ? parts[2] : nil
        } else if head == "selected" || head == "sel", parts.count >= 2 {
            targets = selectedProjectors.isEmpty ? projectors : selectedProjectors
            action = parts[1].lowercased()
            subAction = parts.count >= 3 ? parts[2] : nil
        } else if head == "group", parts.count >= 3 {
            let tag = "#" + parts[1].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            targets = projectors.filter { $0.tags.contains(tag) }
            action = parts[2].lowercased()
            subAction = parts.count >= 4 ? parts[3] : nil
        } else if head == "pj", parts.count >= 3 {
            let key = parts[1].lowercased()
            targets = matchProjectors(byKey: key)
            action = parts[2].lowercased()
            subAction = parts.count >= 4 ? parts[3] : nil
        } else if parts.count >= 2, !matchProjectors(byKey: head).isEmpty {
            // Direct `/1/shutter 1` or `/face-cour/grid 1`
            targets = matchProjectors(byKey: head)
            action = parts[1].lowercased()
            subAction = parts.count >= 3 ? parts[2] : nil
        } else {
            // Direct root command on all projectors: `/shutter 1`, `/blackout`, `/open`, `/grid 1`, `/lens up`, `/input 31`
            targets = projectors
            action = head
            subAction = parts.count >= 2 ? parts[1] : nil
        }

        guard !targets.isEmpty else {
            recordOSCExchange(tx: formattedOSC, rx: "0 target", isError: true)
            return
        }

        let firstArgBool = msg.arguments.first?.boolValue
        let firstArgStr = msg.arguments.first?.stringValue ?? subAction

        switch action {
        case "shutter", "avmt":
            let close: Bool
            if let sub = subAction?.lowercased() {
                close = !(sub == "open" || sub == "0" || sub == "off" || sub == "ouvert" || sub == "unmute")
            } else {
                close = firstArgBool ?? true
            }
            recordOSCExchange(tx: formattedOSC, rx: "AVMT \(close ? "31" : "30") → \(targets.count) VP")
            setShutter(closed: close, on: targets)

        case "blackout", "noir", "close", "mute":
            let close = firstArgBool ?? true
            recordOSCExchange(tx: formattedOSC, rx: "AVMT \(close ? "31" : "30") → \(targets.count) VP")
            setShutter(closed: close, on: targets)

        case "open", "unblank", "unmute":
            let open = firstArgBool ?? true
            recordOSCExchange(tx: formattedOSC, rx: "AVMT \(open ? "30" : "31") → \(targets.count) VP")
            setShutter(closed: !open, on: targets)

        case "power", "powr":
            let on: Bool
            if let sub = subAction?.lowercased() {
                on = (sub == "on" || sub == "1" || sub == "true")
            } else {
                on = firstArgBool ?? true
            }
            recordOSCExchange(tx: formattedOSC, rx: "POWR \(on ? "1" : "0") → \(targets.count) VP")
            setPower(on: on, on: targets)

        case "on", "poweron":
            recordOSCExchange(tx: formattedOSC, rx: "POWR 1 → \(targets.count) VP")
            setPower(on: true, on: targets)

        case "standby", "off", "poweroff":
            recordOSCExchange(tx: formattedOSC, rx: "POWR 0 → \(targets.count) VP")
            setPower(on: false, on: targets)

        case "freeze", "frez":
            let frz: Bool
            if let sub = subAction?.lowercased() {
                frz = !(sub == "0" || sub == "off" || sub == "false")
            } else {
                frz = firstArgBool ?? true
            }
            recordOSCExchange(tx: formattedOSC, rx: "FREZ \(frz ? "1" : "0") → \(targets.count) VP")
            setFreeze(frz, on: targets)

        case "input", "inpt":
            if let code = firstArgStr {
                let resolved = resolveInputCode(code, for: targets.first)
                recordOSCExchange(tx: formattedOSC, rx: "INPT \(resolved) → \(targets.count) VP")
                setInput(resolved, on: targets)
            }

        case "raw":
            if let raw = firstArgStr {
                recordOSCExchange(tx: formattedOSC, rx: "RAW \(raw) → \(targets.count) VP")
                for pj in targets {
                    sendRawCommand(raw, to: pj)
                }
            }

        case "pattern", "grid", "mire":
            if let str = firstArgStr, let pat = OptomaTestPattern.parse(str) {
                recordOSCExchange(tx: formattedOSC, rx: "GRID \(pat.shortLabel) → \(targets.count) VP")
                setTestPattern(pat, on: targets)
            } else if let b = firstArgBool {
                let pat: OptomaTestPattern = b ? .whiteGrid : .off
                recordOSCExchange(tx: formattedOSC, rx: "GRID \(pat.shortLabel) → \(targets.count) VP")
                setTestPattern(pat, on: targets)
            } else {
                // Toggle grid if called with no arguments (`/grid` or `/simplepj/all/grid`)
                let anyGrid = targets.contains { $0.activeTestPattern != .off }
                let pat: OptomaTestPattern = anyGrid ? .off : .whiteGrid
                recordOSCExchange(tx: formattedOSC, rx: "GRID \(pat.shortLabel) → \(targets.count) VP")
                setTestPattern(pat, on: targets)
            }

        case "lens", "optics", "shift", "focus", "zoom", "distortion":
            if let str = firstArgStr {
                let token: String
                if (action == "focus" || action == "zoom" || action == "distortion") && !str.lowercased().hasPrefix(action) {
                    token = "\(action)\(str)"
                } else {
                    token = str
                }
                if let lensAct = OptomaLensAction.parse(token) {
                    let stepArgIdx = (subAction != nil) ? 0 : 1
                    let steps: Int
                    if msg.arguments.count > stepArgIdx {
                        switch msg.arguments[stepArgIdx] {
                        case .int(let i):
                            steps = max(1, min(10, Int(i)))
                        case .float(let f) where f.isFinite:
                            steps = max(1, min(10, Int(f.rounded())))
                        case .string(let s):
                            steps = max(1, min(10, Int(s) ?? (Double(s).map { Int($0.rounded()) } ?? 1)))
                        default:
                            steps = 1
                        }
                    } else {
                        steps = 1
                    }
                    recordOSCExchange(tx: formattedOSC, rx: "LENS \(lensAct.rawValue) ×\(steps) → \(targets.count) VP")
                    triggerLens(lensAct, steps: steps, on: targets)
                }
            }

        default:
            break
        }
    }

    private func recordOSCExchange(tx: String, rx: String, isError: Bool = false) {
        let port = oscServer?.port ?? kSimplePJDefaultOSCInPort
        exchanges.append(
            PJLinkExchange(
                projectorIP: "UDP :\(port)",
                projectorTitle: "OSC",
                tx: tx,
                rx: rx,
                durationMs: 0.1,
                isError: isError
            )
        )
        if exchanges.count > 400 {
            exchanges.removeFirst(exchanges.count - 400)
        }
    }

    private func matchProjectors(byKey key: String) -> [Projector] {
        if let idx = Int(key), idx >= 1, idx <= projectors.count {
            return [projectors[idx - 1]]
        }
        return projectors.filter { pj in
            pj.ip.lowercased() == key
                || pj.endpointLabel.lowercased() == key
                || pj.displayTitle.lowercased().replacingOccurrences(of: " ", with: "-") == key
                || pj.displayTitle.lowercased() == key
                || (pj.pjlinkName?.lowercased() == key)
        }
    }

    private func resolveInputCode(_ input: String, for projector: Projector?) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pj = projector,
           let byName = pj.availableInputs.first(where: { $0.displayName.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return byName.code
        }
        return trimmed
    }

    // MARK: - Local HTTP JSON Server (`127.0.0.1:17930/v1`)

    func startHTTPServer(port: UInt16? = nil) {
        stopHTTPServer()
        let envPort = ProcessInfo.processInfo.environment["SIMPLEPJ_API_PORT"].flatMap(UInt16.init)
        let targetPort = port ?? envPort ?? kSimplePJDefaultHTTPPort

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = targetPort.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            return
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        self.httpListenFDBox.set(fd)
        self.httpPort = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(fd, $0, &clen)
                    }
                }
                if cfd < 0 {
                    if errno == EINTR { continue }
                    break
                }
                var one: Int32 = 1
                setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.handleHTTPConnection(cfd)
                }
            }
        }
    }

    func stopHTTPServer() {
        let fd = httpListenFDBox.get()
        if fd >= 0 {
            httpListenFDBox.set(-1)
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    nonisolated private static func readHTTPRequest(fd: Int32, timeout: TimeInterval = 1.5, maxBytes: Int = 262_144) -> Data {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let deadline = Date().addingTimeInterval(timeout)
        let headerDelimiter = Data("\r\n\r\n".utf8)
        var expectedTotal: Int? = nil

        while data.count < maxBytes {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, Int32(max(20, Int(remaining * 1000))))
            if ready < 0 && errno == EINTR { continue }
            if ready <= 0 { break }
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])

            if expectedTotal == nil, let sepRange = data.range(of: headerDelimiter) {
                let headerEnd = sepRange.upperBound
                let headerStr = String(decoding: data[..<sepRange.lowerBound], as: UTF8.self)
                var contentLength = 0
                for line in headerStr.split(whereSeparator: \.isNewline) {
                    if line.lowercased().hasPrefix("content-length:") {
                        let rawVal = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        if let parsed = Int(rawVal), parsed >= 0 {
                            contentLength = min(parsed, maxBytes)
                        }
                    }
                }
                expectedTotal = headerEnd + contentLength
            }
            if let total = expectedTotal, data.count >= total {
                break
            }
        }
        return data
    }

    nonisolated private static func httpReasonPhrase(for code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 500: return "Internal Server Error"
        default: return "Error"
        }
    }

    nonisolated private static func sendAll(fd: Int32, data: Data) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < rawBuf.count {
                let n = Darwin.send(fd, base.advanced(by: totalSent), rawBuf.count - totalSent, 0)
                if n > 0 {
                    totalSent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    nonisolated private func handleHTTPConnection(_ fd: Int32) {
        defer { Darwin.close(fd) }
        let rawData = Self.readHTTPRequest(fd: fd)
        guard !rawData.isEmpty else { return }
        let requestText = String(decoding: rawData, as: UTF8.self)
        let firstLine = requestText.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let tokens = firstLine.split(separator: " ").map(String.init)
        guard tokens.count >= 2 else { return }
        let method = tokens[0].uppercased()
        let rawTarget = tokens[1]
        let pathParts = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pathParts.first ?? "")
        let query = pathParts.count > 1 ? String(pathParts[1]) : ""

        // Extract JSON body after \r\n\r\n
        var jsonArgs: [String: Any] = [:]
        if let bodyRange = requestText.range(of: "\r\n\r\n") {
            let bodyStr = String(requestText[bodyRange.upperBound...])
            if let data = bodyStr.data(using: .utf8),
               let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                jsonArgs = parsed
            }
        }
        let args = jsonArgs

        let sem = DispatchSemaphore(value: 0)
        let box = LockBox<Data>(Data("{\"ok\":true}".utf8))
        let statusBox = LockBox<Int>(200)
        let contentTypeBox = LockBox<String>("application/json; charset=utf-8")

        Task { @MainActor [weak self] in
            defer { sem.signal() }
            guard let self else { return }
            self.dispatchHTTPRequest(
                method: method,
                path: path,
                query: query,
                args: args,
                box: box,
                statusBox: statusBox,
                contentTypeBox: contentTypeBox
            )
        }
        _ = sem.wait(timeout: .now() + 3.0)

        let body = box.get()
        let code = statusBox.get()
        let ctype = contentTypeBox.get()
        let reason = Self.httpReasonPhrase(for: code)
        let header = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(ctype)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        Self.sendAll(fd: fd, data: response)
    }

    private func resolveHTTPTargets(_ target: String?) -> [Projector] {
        let key = (target ?? "all").trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty || key.lowercased() == "all" {
            return projectors
        }
        if key.hasPrefix("#") {
            let tag = key.lowercased()
            return projectors.filter { $0.tags.contains(tag) }
        }
        return matchProjectors(byKey: key.lowercased())
    }

    private func dispatchHTTPRequest(
        method: String,
        path: String,
        query: String,
        args: [String: Any],
        box: LockBox<Data>,
        statusBox: LockBox<Int>,
        contentTypeBox: LockBox<String>
    ) {
        func writeJSON(_ dict: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                box.set(data)
            }
        }

        switch (method, path) {
        case ("GET", "/v1/state"), ("GET", "/v1/status"):
            writeJSON([
                "app": "SimplePJ",
                "version": AppVersion.current.version,
                "projectorCount": projectors.count,
                "onlineCount": onlineCount,
                "projectingCount": projectingCount,
                "shutterClosedCount": shutterClosedCount,
                "standbyCount": standbyCount,
                "alertCount": alertCount,
                "groups": allTags.map { ["tag": $0.tag, "count": $0.count] },
                "scanRange": rangeInput,
                "isScanning": isScanning,
                "isDemoRigActive": isDemoRigActive,
                "pollIntervalSeconds": pollInterval.rawValue,
                "oscInPort": Int(oscServer?.port ?? kSimplePJDefaultOSCInPort),
                "apiPort": Int(httpPort),
                "statusMessage": statusMessage,
            ])

        case ("GET", "/v1/projectors"):
            let doc = FleetDocument(scanRange: rangeInput, projectors: projectors)
            if let json = try? doc.encodeJSON() {
                box.set(json)
            }

        case ("GET", "/v1/help"):
            writeJSON([
                "app": "SimplePJ",
                "httpEndpoints": [
                    "GET /v1/state",
                    "GET /v1/projectors",
                    "GET /v1/help",
                    "GET /v1/snapshot.png?view=cards|table",
                    "POST /v1/shutter {\"target\":\"all|#tag|1|ip\",\"closed\":true,\"mode\":\"all|video|audio\"}",
                    "POST /v1/power {\"target\":\"all|#tag|1|ip\",\"on\":true}",
                    "POST /v1/input {\"target\":\"all|#tag|1|ip\",\"code\":\"31|HDMI 1\"}",
                    "POST /v1/freeze {\"target\":\"all|#tag|1|ip\",\"freeze\":true}",
                    "POST /v1/pattern {\"target\":\"all|#tag|1|ip\",\"pattern\":\"off|white-grid|green-grid|magenta-grid|white|black|bars\"}",
                    "POST /v1/lens {\"target\":\"all|#tag|1|ip\",\"action\":\"up|down|left|right|focus+|focus-|zoom+|zoom-|center|unlock|lock\",\"steps\":1}",
                    "POST /v1/discover {\"range\":\"10.0.0.0/24\",\"simulate\":true,\"importProjectorManager\":true}",
                    "POST /v1/projectors {\"ip\":\"10.0.0.2\",\"port\":4352,\"label\":\"Face Cour #face\",\"password\":\"\"}",
                    "POST /v1/command {\"target\":\"1\",\"raw\":\"%1LAMP ?\",\"refresh\":true}",
                    "POST /v1/refresh",
                ],
                "oscAddresses": [
                    "/simplepj/all/shutter 1|0",
                    "/simplepj/all/power 1|0",
                    "/simplepj/all/freeze 1|0",
                    "/simplepj/all/input <code|name>",
                    "/simplepj/group/<tag>/shutter 1|0",
                    "/simplepj/pj/<index|ip|name>/shutter 1|0",
                    "/simplepj/pj/<index|ip|name>/input <code|name>",
                    "/simplepj/pj/<index|ip|name>/pattern <off|white-grid|green-grid|magenta-grid>",
                    "/simplepj/pj/<index|ip|name>/lens <up|down|left|right|focus+|focus-|zoom+|zoom-|center|unlock>",
                    "/simplepj/pj/<index|ip|name>/raw \"%1LAMP ?\"",
                    "/simplepj/refresh",
                ],
                "appleScript": [
                    "tell application \"SimplePJ\" to PowerOn 0",
                    "tell application \"SimplePJ\" to PowerOff 0",
                    "tell application \"SimplePJ\" to AvMute 0",
                    "tell application \"SimplePJ\" to AvUnMute 0",
                    "tell application \"SimplePJ\" to Inpt {31, 0}",
                ],
            ])

        case ("GET", "/v1/snapshot.png"):
            let snapshotModel = AppModel(startServices: false, persistEnabled: false)
            snapshotModel.fleet.projectors = self.projectors
            snapshotModel.fleet.selection = self.selection
            snapshotModel.fleet.rangeInput = self.rangeInput
            if snapshotModel.fleet.projectors.isEmpty {
                SyntheticFleet.load(into: snapshotModel)
            }
            if query.contains("view=table") {
                snapshotModel.viewMode = .table
            }
            if let png = Snapshot.renderOffscreenPNG(model: snapshotModel) {
                contentTypeBox.set("image/png")
                box.set(png)
            }

        case ("POST", "/v1/shutter"):
            let targets = resolveHTTPTargets(args["target"] as? String)
            let closed = (args["closed"] as? Bool) ?? true
            let mode = ((args["mode"] as? String) ?? "all").lowercased()
            if mode == "video" {
                setVideoMute(closed, on: targets)
            } else if mode == "audio" {
                setAudioMute(closed, on: targets)
            } else {
                setShutter(closed: closed, on: targets)
            }
            writeJSON(["ok": true, "targetCount": targets.count, "closed": closed, "mode": mode])

        case ("POST", "/v1/power"):
            let targets = resolveHTTPTargets(args["target"] as? String)
            let on = (args["on"] as? Bool) ?? true
            setPower(on: on, on: targets)
            writeJSON(["ok": true, "targetCount": targets.count, "on": on])

        case ("POST", "/v1/input"):
            let targets = resolveHTTPTargets(args["target"] as? String)
            let rawCode = (args["code"] as? String) ?? "31"
            let resolved = resolveInputCode(rawCode, for: targets.first)
            setInput(resolved, on: targets)
            writeJSON(["ok": true, "targetCount": targets.count, "code": resolved])

        case ("POST", "/v1/freeze"):
            let targets = resolveHTTPTargets(args["target"] as? String)
            let freeze = (args["freeze"] as? Bool) ?? true
            setFreeze(freeze, on: targets)
            writeJSON(["ok": true, "targetCount": targets.count, "freeze": freeze])

        case ("POST", "/v1/pattern"):
            let targets = resolveHTTPTargets(args["target"] as? String)
            let rawPattern = (args["pattern"] as? String) ?? ((args["code"] as? Int).map(String.init) ?? "white-grid")
            let pat = OptomaTestPattern.parse(rawPattern) ?? .whiteGrid
            setTestPattern(pat, on: targets)
            writeJSON(["ok": true, "targetCount": targets.count, "pattern": pat.shortLabel, "code": pat.rawValue])

        case ("POST", "/v1/lens"):
            let targets = resolveHTTPTargets(args["target"] as? String)
            let rawAction = (args["action"] as? String) ?? "up"
            let steps = (args["steps"] as? Int) ?? 1
            guard let act = OptomaLensAction.parse(rawAction) else {
                statusBox.set(400)
                writeJSON(["error": "invalid lens action '\(rawAction)'"])
                return
            }
            triggerLens(act, steps: steps, on: targets)
            writeJSON(["ok": true, "targetCount": targets.count, "action": act.rawValue, "steps": steps])

        case ("POST", "/v1/discover"):
            if (args["importProjectorManager"] as? Bool) == true {
                let imported = importFromProjectorManager()
                writeJSON(["ok": true, "importedFromProjectorManager": imported, "projectorCount": projectors.count])
            } else if (args["simulate"] as? Bool) == true {
                toggleSimulatedStageRig()
                writeJSON(["ok": true, "isDemoRigActive": isDemoRigActive, "projectorCount": projectors.count])
            } else {
                if let r = args["range"] as? String, !r.isEmpty {
                    rangeInput = r
                }
                startDiscovery()
                writeJSON(["ok": true, "scanning": rangeInput])
            }

        case ("POST", "/v1/projectors"):
            guard let rawIP = args["ip"] as? String else {
                statusBox.set(400)
                writeJSON(["error": "missing 'ip'"])
                return
            }
            let ip = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
            guard IPv4Range.uint32(from: ip) != nil else {
                statusBox.set(400)
                writeJSON(["error": "invalid IPv4 address '\(ip)'"])
                return
            }
            let rawPort = (args["port"] as? Int) ?? Int(kPJLinkDefaultPort)
            guard let port = UInt16(exactly: rawPort), port > 0 else {
                statusBox.set(400)
                writeJSON(["error": "invalid port '\(rawPort)' (expected 1...65535)"])
                return
            }
            let pj = addProjector(
                ip: ip,
                port: port,
                label: args["label"] as? String,
                password: (args["password"] as? String) ?? "",
                notes: args["notes"] as? String
            )
            writeJSON(["ok": true, "id": pj.id.uuidString, "ip": pj.ip, "port": Int(pj.port), "label": pj.displayTitle])

        case ("POST", "/v1/command"):
            if (args["refresh"] as? Bool) == true {
                refreshAll(includeIdentity: true)
                writeJSON(["ok": true, "refreshed": projectors.count])
            } else if let raw = args["raw"] as? String, !raw.isEmpty {
                let targets = resolveHTTPTargets(args["target"] as? String)
                for pj in targets {
                    sendRawCommand(raw, to: pj)
                }
                writeJSON(["ok": true, "raw": raw, "targetCount": targets.count])
            } else {
                refreshAll()
                writeJSON(["ok": true])
            }

        case ("POST", "/v1/all/shutter/close"):
            setShutter(closed: true, on: projectors)
        case ("POST", "/v1/all/shutter/open"):
            setShutter(closed: false, on: projectors)
        case ("POST", "/v1/all/power/on"):
            setPower(on: true, on: projectors)
        case ("POST", "/v1/all/power/off"):
            setPower(on: false, on: projectors)
        case ("POST", "/v1/refresh"):
            refreshAll()

        default:
            statusBox.set(404)
            writeJSON(["error": "not found", "path": path])
        }
    }

    func stopAllServices() {
        pollTimerBox.get()?.invalidate()
        pollTimerBox.set(nil)
        oscServer?.stop()
        oscServerBox.set(nil)
        stopHTTPServer()
        demoRig.stopAll()
    }
}

/// Thread-safe value box for cross-isolation flags.
final class LockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}
