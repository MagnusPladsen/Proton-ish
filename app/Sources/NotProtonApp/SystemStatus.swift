// Logic behind Status view

import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

enum AppVersion {
    static let fallback = "0.1.0-dev"

    static var bundled: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? fallback
    }
}

struct StatusSnapshot: Sendable {
    var steam: SteamDeployment
    var steamRunning: Bool
    var steamCannotUpdate = false
    var updateBlocked: Bool
    var crossOver: [CrossOverInstall]
    var crossOverLicense: [String: CrossOverLicense.Status] = [:]
    var runner: RunnerState
    var payload: PayloadState
    var installedRunners: [RunnerBuild] = []
    var orphanedRunners: [String] = []
    var damagedRunners: [String] = []
    var installContent: DeploymentContent.Status = .unchecked
    var highball: [HighballEngine] = []
    var defaultToolRequest: String?
    var steamDefaultTool: String?
    // What Steam's own config names right now; the request above applies when Steam starts
    var steamLiveDefaultTool: String?
    var otherEngineFixes: Bool = true
    var rosettaMissing = false
    var rumbleEnabled = true
    var inputgenEnabled = true

    static func capture(bundledVersion: String) -> StatusSnapshot {
        let installs = CrossOverSource.discover()
        var licenses: [String: CrossOverLicense.Status] = [:]
        for install in installs where install.isUsable {
            licenses[install.id] = CrossOverLicense.check(crossOverRoot: install.crossOverRoot)
        }

        let runner = RunnerStore.state()
        let installed = RunnerStore.installedBuilds()

        return StatusSnapshot(
            steam: SteamBundle.deployment(bundledVersion: bundledVersion),
            steamRunning: SteamBundle.isRunning,
            steamCannotUpdate: SteamBundle.cannotUpdate(),
            updateBlocked: UpdateBlock.isPresent(),
            crossOver: installs,
            crossOverLicense: licenses,
            runner: runner,
            payload: PayloadInspector.inspect(builds: installed),
            installedRunners: installed,
            orphanedRunners: RunnerStore.orphanedClones(),
            damagedRunners: RunnerStore.damagedClones(),
            installContent: DeploymentContent.current(version: bundledVersion),
            highball: HighballSource.discover(),
            defaultToolRequest: DefaultTool.request(),
            steamDefaultTool: DefaultTool.steamDefault(),
            steamLiveDefaultTool: SteamCompatConfig.defaultTool(at: SupportPaths.Steam.compatConfig),
            otherEngineFixes: OtherEngineFixes.isOn(),
            rosettaMissing: Rosetta.isMissing(),
            rumbleEnabled: OffSwitch.isEnabled(marker: SupportPaths.rumbleOff),
            inputgenEnabled: OffSwitch.isEnabled(marker: SupportPaths.inputgenOff)
        )
    }
}

@MainActor
@Observable
final class SystemStatus {

    var snapshot: StatusSnapshot?
    var isRefreshing = false
    var activity: String?
    var outcome: String?
    var showsSteamInputNotice = false
    private(set) var highlightedRow: String?
    @ObservationIgnored private var highlightReset: Task<Void, Never>?
    private(set) var failure: String?
    private(set) var failureRemedy: Remedy?

    private var runInFlight = false
    // Tests replace the refresh so a run does not modify the real Steam/support folders
    // if run on an actual user's machine.
    @ObservationIgnored var refreshAfterRun: @MainActor (SystemStatus) async -> Void = { await $0.refresh() }
    private var checkingLicense = false

    var isBusy: Bool { activity != nil || runInFlight || checkingLicense }
    var isIdle: Bool { !isBusy && !isRefreshing }
    var canInstall: Bool { isIdle && snapshot?.installContent.blocksInstallation != true }

    enum Confirmation: Identifiable, Hashable {
        case replaceSteam
        case blockUpdates
        case installUnlicensed
        case toolUnlicensed
        case removeBuild
        case removeEverything

        var id: Self { self }
    }

    var pendingConfirmation: Confirmation?
    var generation = 0

    func beginRun(_ label: String) -> Int {
        activity = label
        AppLog.note("run begin: \(label)")
        return generation
    }

    func report(_ run: Int, _ label: String) {
        guard run == generation else { return }
        activity = label
        AppLog.note("run step: \(label)")
    }

    func endRun() {
        generation += 1
        activity = nil
        AppLog.note("run end\(failure == nil ? "" : " (failed)")")
    }

    private func record(_ error: Error) {
        setFailure(error)
        if let refusal = error as? WriteRefused {
            AppLog.note("run failed: cannot write \(refusal.path)")
        } else {
            AppLog.note("run failed: \(error.localizedDescription)")
        }
    }

    func setFailure(_ message: String) {
        failure = message
        failureRemedy = nil
    }

    func setFailure(_ error: Error) {
        let report = FailureReport([error])
        failure = report?.message
        failureRemedy = report?.remedy
    }

    func clearFailure() {
        failure = nil
        failureRemedy = nil
    }

    var usableCrossOver: CrossOverInstall? {
        snapshot?.crossOver.first(where: \.isUsable)
    }

    var usableCrossOvers: [CrossOverInstall] {
        snapshot?.crossOver.filter(\.isUsable) ?? []
    }

    var crossOverRows: [CrossOverRow] {
        guard let snapshot else { return [] }
        var unpatched: [String] = []
        if case .unpatched(let builds, _) = snapshot.runner { unpatched = builds }
        // Highball runners have their own section
        let isCrossOver = { (build: String) in SupportPaths.runtime(forBuild: build) == .crossover }
        return CrossOverRow.rows(
            installs: snapshot.crossOver,
            licenses: snapshot.crossOverLicense,
            installed: snapshot.installedRunners.filter { $0.runtime == .crossover },
            damaged: snapshot.damagedRunners.filter(isCrossOver),
            orphaned: snapshot.orphanedRunners.filter(isCrossOver),
            unpatched: unpatched.filter(isCrossOver)
        )
    }

    var repairSource: CrossOverInstall? {
        let builds = snapshot?.runner.builds ?? []
        for wanted in builds {
            let found = usableCrossOvers.first { install in
                if case .supported(let build) = install.support { return build.id == wanted }
                return false
            }
            if let found { return found }
        }
        return nil
    }

    var setupSource: CrossOverInstall? { repairSource ?? usableCrossOver }

    func checkLicense(for chosen: CrossOverInstall? = nil) async -> CrossOverLicense.Status? {
        guard let install = chosen ?? usableCrossOver else { return nil }
        let status = await Task.detached(priority: .userInitiated) {
            CrossOverLicense.check(crossOverRoot: install.crossOverRoot)
        }.value
        snapshot?.crossOverLicense[install.id] = status
        return status
    }

    enum Request {
        case install
        case compatibilityTool
    }

    nonisolated static func activationQuestion(
        _ request: Request, licensed: Bool?, runner: RunnerState
    ) -> Confirmation? {
        guard licensed == false else { return nil }
        switch request {
        case .install: return runner == RunnerState.none ? .installUnlicensed : nil
        case .compatibilityTool: return .toolUnlicensed
        }
    }

    func requestInstall() async {
        guard canInstall else { return }
        checkingLicense = true
        defer { checkingLicense = false }
        if let question = Self.activationQuestion(
            .install,
            licensed: await checkLicense()?.licensed,
            runner: snapshot?.runner ?? RunnerState.none
        ) {
            pendingConfirmation = question
        } else {
            await installIntoSteam()
        }
    }

    func requestCompatibilityTool(
        from chosen: CrossOverInstall? = nil, replacingExisting: Bool = false
    ) async {
        guard canInstall else { return }
        checkingLicense = true
        defer { checkingLicense = false }
        let install = chosen ?? setupSource
        if let question = Self.activationQuestion(
            .compatibilityTool,
            licensed: await checkLicense(for: install)?.licensed,
            runner: snapshot?.runner ?? RunnerState.none
        ) {
            pendingConfirmation = question
        } else {
            await setUpRunner(from: install, replacingExisting: replacingExisting)
        }
    }

    private(set) var pendingRemoval: String?

    func requestBuildRemoval(_ build: String) {
        guard canInstall else { return }
        pendingRemoval = build
        pendingConfirmation = .removeBuild
    }

    func cancelBuildRemoval() {
        pendingRemoval = nil
    }

    func removePendingBuild() async {
        guard let build = pendingRemoval else { return }
        pendingRemoval = nil
        await perform(from: RunnerInstaller.removeStep) { _ in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireUnblockedContent()
            let changed = try await Task.detached(priority: .userInitiated) {
                // perform refreshes storage after the removal and reports cache failures there.
                try RunnerInstaller.removeClone(forBuild: build, libraries: [])
            }.value
            let removed = String(localized: "Removed build \(SupportedRunners.displayVersion(forID: build)).")
            return changed && SteamBundle.isRunning ? "\(removed) \(Self.toolsRestartHint)" : removed
        }
    }

    func addCrossOver() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Select a copy of CrossOver.")
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)

        guard panel.runModal() == .OK, let picked = panel.url else { return }

        clearFailure()
        outcome = nil

        guard CrossOverSource.looksLikeCrossOver(picked) else {
            setFailure(String(localized: "\(picked.lastPathComponent) is not a valid copy of CrossOver."))
            AppLog.note("crossOver choice refused: \(picked.path(percentEncoded: false))")
            return
        }

        await refresh()
        if let row = CrossOverRow.listing(CrossOverSource.inspect(bundle: picked), in: crossOverRows) {
            AppLog.note("crossOver already listed: \(picked.path(percentEncoded: false))")
            highlight(row)
            return
        }
        CrossOverSource.addManualBundle(picked)
        AppLog.note("crossOver added: \(picked.path(percentEncoded: false))")
        await refresh()
    }

    func chooseSteam() async {
        let current = SupportPaths.Steam.app
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Select your copy of Steam.")
        panel.directoryURL = current.deletingLastPathComponent()

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let picked = URL(filePath: url.path)

        clearFailure()
        outcome = nil

        func same(_ a: URL, _ b: URL) -> Bool {
            a.standardizedFileURL.path(percentEncoded: false) == b.standardizedFileURL.path(percentEncoded: false)
        }
        guard !same(picked, current) else { return }
        if SupportPaths.Steam.isUnreachable(current) {
            let alert = NSAlert()
            alert.messageText = String(localized: "Steam at \(current.path(percentEncoded: false)) isn't connected.")
            alert.informativeText = String(localized: "If Proton-ish is installed there, it will stay installed. Continue anyway?")
            alert.addButton(withTitle: String(localized: "Continue Anyway"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            if let refusal = Self.steamChoiceRefusal(picked, current: current) {
                setFailure(refusal)
                AppLog.note("steam choice refused: \(picked.path(percentEncoded: false))")
                return
            }

            if same(picked, SupportPaths.Steam.defaultApp) {
                UserDefaults.standard.removeObject(forKey: SupportPaths.Steam.appPathKey)
            } else {
                UserDefaults.standard.set(picked.path(percentEncoded: false), forKey: SupportPaths.Steam.appPathKey)
            }
        } catch {
            setFailure(error)
            return
        }
        AppLog.note("steam chosen: \(picked.path(percentEncoded: false))")
        await refresh()
    }

    static func steamChoiceRefusal(
        _ picked: URL, current: URL, insert: String? = SteamBundle.currentInsert()
    ) -> String? {
        guard Bundle(url: picked)?.bundleIdentifier == SteamRepair.valveIdentifier else {
            return String(localized: "\(picked.lastPathComponent) is not Steam.")
        }
        guard !picked.path(percentEncoded: false).contains(":") else {
            return String(localized: "Proton-ish cannot use Steam from a folder with a colon in its name.")
        }
        let deployed = SupportPaths.Steam.deployedDylib(inBundle: current).path(percentEncoded: false)
        if let insert, insert.split(separator: ":").contains(Substring(deployed)) {
            return String(localized: "Proton-ish is installed in \(current.path(percentEncoded: false)). Use Repair Steam to remove it before choosing another copy of Steam.")
        }
        return nil
    }

    private func highlight(_ row: CrossOverRow) {
        AccessibilityNotification.Announcement(String(localized: "\(row.title) is already listed.")).post()
        highlightReset?.cancel()
        highlightedRow = row.id
        highlightReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.highlightedRow = nil
        }
    }

    func removeFromList(_ install: CrossOverInstall) async {
        guard isIdle else { return }
        clearFailure()
        outcome = nil
        CrossOverSource.removeManualBundle(install.bundle)
        AppLog.note("crossOver removed from list: \(install.id)")
        await refresh()
    }

    private static let toolsRestartHint = String(localized: "Restart Steam to update its list of compatibility tools.")

    private func runnerOutcome(_ result: RunnerSetup.Outcome) -> String {
        if result.stagedNothing { return String(localized: "Compatibility tool is already set up.") }
        guard result.toolsChanged, SteamBundle.isRunning else { return String(localized: "Compatibility tool ready.") }
        return String(localized: "Compatibility tool ready. \(Self.toolsRestartHint)")
    }

    func perform(
        from first: String,
        _ body: (_ progress: @escaping @Sendable (String) -> Void) async throws -> String?
    ) async {
        guard !runInFlight else {
            AppLog.note("run refused: '\(first)' overlaps a run already in flight")
            return
        }
        runInFlight = true
        defer { runInFlight = false }

        clearFailure()
        outcome = nil
        let run = beginRun(first)
        defer { endRun() }

        do {
            outcome = try await body { label in
                Task { @MainActor in self.report(run, label) }
            }
        } catch {
            record(error)
        }

        await refreshAfterRun(self)
    }

    private func setUpRunner(from install: CrossOverInstall?, replacingExisting: Bool = false) async {
        guard let install else {
            setFailure(String(localized: "No supported copy of CrossOver found."))
            AppLog.note("run refused: no supported CrossOver")
            outcome = nil
            return
        }

        await perform(from: RunnerSetup.Phase.cloning.label) { progress in
            // Cached sizes outlive a recopy of the same build
            if case .supported(let build) = install.support { runnerSizes[build.id] = nil }
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent()
            let result = try await Task.detached(priority: .userInitiated) {
                try RunnerSetup.run(from: install, replacingExisting: replacingExisting) {
                    progress($0.label)
                }
            }.value

            return runnerOutcome(result)
        }
    }

    func setUpHighball(_ engine: HighballEngine, replacingExisting: Bool = false) async {
        await perform(from: RunnerSetup.Phase.cloning.label) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent()
            let result = try await Task.detached(priority: .userInitiated) {
                try RunnerSetup.run(from: engine, replacingExisting: replacingExisting) {
                    progress($0.label)
                }
            }.value

            return runnerOutcome(result) + adoptHighballAsDefault()
        }
    }

    // Option C: Highball becomes Steam's default for Windows games only when Steam has no default;
    // a default that is already ours follows the newest Highball build set up
    private func adoptHighballAsDefault() -> String {
        let request = DefaultTool.request()
        guard let tool = DefaultTool.highballTool(installed: RunnerStore.installedBuilds()) else { return "" }
        if DefaultTool.shouldAdopt(request: request, steamDefault: DefaultTool.steamDefault()) {
            guard (try? DefaultTool.set(tool)) != nil else { return "" }
            return " " + String(localized: "Highball is now Steam's default for Windows games.")
        }
        if DefaultTool.shouldFollow(request: request, newest: tool) {
            guard (try? DefaultTool.set(tool)) != nil else { return "" }
            return " " + String(localized: "Steam's default for Windows games is now \(DefaultTool.display(of: tool)).")
        }
        return ""
    }

    func setDefaultTool(on wanted: Bool) async {
        await perform(from: DefaultTool.step) { _ in
            if wanted {
                guard let tool = DefaultTool.highballTool(installed: RunnerStore.installedBuilds()) else {
                    throw StepFailure(step: DefaultTool.step, detail: String(localized: "Set up the Highball engine first."))
                }
                try DefaultTool.set(tool)
                return String(localized: "Highball is Steam's default for Windows games from the next Steam start.")
            }
            try DefaultTool.clear()
            return String(localized: "Steam's default tool is cleared at the next Steam start.")
        }
    }

    func setOtherEngineFixes(on wanted: Bool) async {
        await perform(from: OtherEngineFixes.step) { _ in
            try OtherEngineFixes.set(wanted)
            return wanted
                ? String(localized: "Game fixes verified on other engines apply from the next game launch.")
                : String(localized: "Only game fixes verified on this engine apply from the next game launch.")
        }
    }

    // Downloads the engine with Highball's own code, then sets it up like a found engine
    func downloadHighballEngine(acceptD3DMetal: Bool) async {
        await perform(from: HighballInstaller.step) { progress in
            guard let build = HighballInstaller.build else {
                throw StepFailure(step: HighballInstaller.step,
                                  detail: String(localized: "This build of Proton-ish supports no Highball engine."))
            }
            let payload = try InstallPayload.locate()
            try await HighballInstaller.run(
                helper: payload.highballEnv,
                arguments: HighballInstaller.arguments(manifest: HighballInstaller.manifest(in: payload, build: build),
                                                       acceptD3DMetal: acceptD3DMetal),
                progress: progress)
            guard let engine = HighballSource.discover().first(where: { $0.id == build.bundleVersion && $0.isUsable }) else {
                throw StepFailure(step: HighballInstaller.step,
                                  detail: String(localized: "The engine downloaded, but Proton-ish cannot use it. Open Proton-ish's log for details."))
            }
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            do {
                try await requireInstallableContent()
            } catch {
                return String(localized: "Highball engine downloaded. Click Install, then Set Up next to the engine.")
            }
            let result = try await Task.detached(priority: .userInitiated) {
                try RunnerSetup.run(from: engine) { progress($0.label) }
            }.value
            return runnerOutcome(result) + adoptHighballAsDefault()
        }
    }

    func enableD3DMetal(_ engine: HighballEngine) async {
        await perform(from: String(localized: "Enable D3DMetal")) { progress in
            let payload = try InstallPayload.locate()
            try await HighballInstaller.run(helper: payload.highballEnv,
                                            arguments: ["accept", "--engine", engine.id], progress: progress)
            do { try RendererList.sync() } catch { AppLog.note("renderer list not written: \(error)") }
            return String(localized: "D3DMetal is enabled for \(engine.displayName).")
        }
    }

    enum HighballCopy: Sendable, Equatable { case notSetUp, ready, needsRepair }

    nonisolated static func highballCopy(_ build: String, installed: [RunnerBuild], runner: RunnerState) -> HighballCopy {
        guard installed.contains(where: { $0.id == build }) else { return .notSetUp }
        if case .unpatched(let builds, _) = runner, builds.contains(build) { return .needsRepair }
        return .ready
    }

    // Copies left behind when their build is no longer supported, so they can still be removed
    nonisolated static func highballOrphans(_ orphaned: [String], runners: URL = SupportPaths.runners) -> [String] {
        orphaned.filter { SupportPaths.runtime(forBuild: $0, runners: runners) == .highball }
    }

    // What the Highball section says when no engine can be set up
    nonisolated static func highballNotice(engines: [HighballEngine]) -> String? {
        guard !engines.isEmpty, !engines.contains(where: \.isUsable) else { return nil }
        if let newer = engines.first(where: { $0.id.hasPrefix("x64-crossover") }) {
            return String(localized: "Highball engine \(newer.id) isn't supported yet.")
        }
        return String(localized: "Proton-ish needs Highball's Wine 11 engine. Switch an environment to Wine 11 in its settings in Highball.")
    }

    func fetchValveBinaries() async {
        guard canInstall else { return }
        await perform(from: ValveFetcher.Phase.verifying.label) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            try await requireInstallableContent()
            let result = try await ValveFetcher.run { progress($0.label) }
            return result.wroteNothing ? nil : String(localized: "Downloaded missing components.")
        }
    }

    static let steamInputNoticeTitle = String(localized: "Steam Input needs a permission!")
    static let steamInputNotice = String(localized: """
            Steam Input needs your help in order to function. If you use controllers, please read this!

            You need to go to System Settings - Privacy & Security - System & App Protection Override and add Steam to the list. Steam Input requires this permission with or without Proton-ish. Prior to 27.3, this permission request was shown to the user as a system dialog when Steam requested it and was presented as being for Input Monitoring and for Accessibility. 27.3 changes that.

            When Proton-ish is installed, previously granted permissions for Steam are reset. So…please grant this permission if you want Steam Input to work. Otherwise, you can skip this.
            """)

    private static let steamInputNoticeKey = "steamInputNoticeShown"
    private static let steamInputNoticePendingKey = "steamInputNoticePending"

    func dismissSteamInputNotice() {
        showsSteamInputNotice = false
    }

    private static let restartHint = String(localized: "Steam was stopped, so start it again.")
    private static let permissionsHint = String(localized: "macOS did not reset Steam's permissions, so Steam Input and Remote Play may not work. Reset them in Status.")

    private static let toolNotActivated =
        String(localized: "The compatibility tool was not set up because CrossOver is not activated.")

    private func requireInstallableContent() async throws {
        try await requireUnblockedContent()
        let running = await Task.detached(priority: .utility) {
            RunnerStore.clonedBuilds().contains {
                RunnerInstaller.isRunning(from: SupportPaths.runnerRoot(forBuild: $0))
            }
        }.value
        guard !running else {
            throw StepFailure(step: SteamInstaller.step, detail: String(localized: "A game or Wine tool is running. Quit it before updating Proton-ish."))
        }
    }

    private func requireUnblockedContent() async throws {
        let version = AppVersion.bundled
        let content = await Task.detached(priority: .utility) {
            DeploymentContent.current(version: version)
        }.value
        snapshot?.installContent = content
        guard !content.blocksInstallation else {
            throw StepFailure(step: SteamInstaller.step,
                              detail: String(localized: "Installation is blocked. Refresh Status and use the Proton-ish app that installed this build."))
        }
    }

    func installIntoSteam() async {
        defer {
            let defaults = UserDefaults.standard
            if failure == nil, defaults.bool(forKey: Self.steamInputNoticePendingKey),
               !defaults.bool(forKey: Self.steamInputNoticeKey) {
                defaults.set(true, forKey: Self.steamInputNoticeKey)
                defaults.removeObject(forKey: Self.steamInputNoticePendingKey)
                AppLog.note("steam input: permission notice shown")
                showsSteamInputNotice = true
            }
        }
        await perform(from: InstallPhase.checkingPayload.label) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            let result = try await Task.detached(priority: .userInitiated) {
                try SteamInstaller.run(holdingInstallationLock: true, report: { progress($0.label) })
            }.value

            if result.permissionsReset {
                UserDefaults.standard.set(true, forKey: Self.steamInputNoticePendingKey)
            }
            var parts = [String(localized: "Proton-ish successfully installed.")]
            if result.stoppedClient { parts.append(Self.restartHint) }
            if result.permissionsResetFailed { parts.append(Self.permissionsHint) }
            let install = usableCrossOver
            let state = await Task.detached(priority: .userInitiated) {
                (runner: RunnerStore.state(),
                 payload: PayloadInspector.inspect(),
                 license: install.map { CrossOverLicense.check(crossOverRoot: $0.crossOverRoot) })
            }.value

            if let install, state.license?.licensed == true, state.runner == .none {
                progress(String(localized: "Setting up compatibility tool"))
                // A tool that came up is the expected case and goes unsaid. Failure
                // throws, and an unactivated CrossOver is reported below.
                _ = try await Task.detached(priority: .userInitiated) {
                    try RunnerSetup.run(from: install) { progress($0.label) }
                }.value
            } else if install != nil, state.license?.licensed == false, state.runner == .none {
                // Not a failure, NotProton was installed but without a compatibility tool
                parts.append(Self.toolNotActivated)
            }

            // Fetch binaries from Valve
            let valve = try ValvePackageManifest.bundled()
            let needsValve = await Task.detached(priority: .utility) {
                valve.files.contains { Digest.sha256IfPresent(SupportPaths.bridge.appending(path: $0.bridgePath)) != $0.sha256 }
            }.value
            if needsValve {
                progress(String(localized: "Downloading missing components"))
                _ = try await ValveFetcher.run { progress($0.label) }
            }

            try await Task.detached(priority: .userInitiated) {
                try SteamInstaller.finish(result)
            }.value

            return parts.joined(separator: " ")
        }
    }

    func setUpdateBlock(_ blocked: Bool) async {
        await perform(from: blocked ? String(localized: "Blocking Steam client updates")
                                    : String(localized: "Allowing Steam client updates")) { _ in
            if blocked {
                try UpdateBlock.write()
                return String(localized: "Steam client updates are blocked.")
            }

            try UpdateBlock.remove()
            return String(localized: "Steam client updates are allowed.")
        }
    }

    func setRumble(_ enabled: Bool) async {
        await perform(from: enabled ? String(localized: "Turning on rumble support")
                                    : String(localized: "Turning off rumble support")) { _ in
            try OffSwitch.set(enabled, marker: SupportPaths.rumbleOff)
            return enabled
                ? String(localized: "Rumble support is on.")
                : String(localized: "Rumble support is off.")
        }
    }

    func setInputgen(_ enabled: Bool) async {
        await perform(from: enabled ? String(localized: "Turning on support for multiple simultaneous controllers")
                                    : String(localized: "Turning off support for multiple simultaneous controllers")) { _ in
            try OffSwitch.set(enabled, marker: SupportPaths.inputgenOff)
            return enabled
                ? String(localized: "Support for multiple simultaneous controllers is on.")
                : String(localized: "Support for multiple simultaneous controllers is off.")
        }
    }

    func repairSteam() async {
        await perform(from: RepairPhase.checking.label) { progress in
            let lock = try DeploymentContent.acquireInstallationLock()
            defer { lock.release() }
            let result = try await SteamRepair.run(report: { progress($0.label) })

            var parts = [String(localized: "Steam restored to its original state.")]
            if result.stoppedClient { parts.append(Self.restartHint) }
            if result.permissionsResetFailed { parts.append(Self.permissionsHint) }
            return parts.joined(separator: " ")
        }
    }

    func resetSteamPermissions() async {
        await perform(from: String(localized: "Resetting Steam's permissions")) { _ in
            guard SteamBundle.resetPermissions() else {
                throw StepFailure(
                    step: String(localized: "Reset Steam's permissions"),
                    detail: String(localized: "macOS did not reset Steam's permissions.")
                )
            }
            return SteamBundle.isRunning
                ? String(localized: "Steam's permissions were reset. Restart Steam so macOS asks again.")
                : String(localized: "Steam's permissions were reset. Steam asks for them again when it needs them.")
        }
    }

    func removeEverything() async {
        await perform(from: UninstallPhase.stoppingClient.label) { progress in
            let result = try await Uninstall.run { progress($0.label) }
            UserDefaults.standard.removeObject(forKey: Self.steamInputNoticeKey)
            UserDefaults.standard.removeObject(forKey: Self.steamInputNoticePendingKey)

            if let partial = result.partialRemoval { return partial }
            let removed = result.steamNeedsRedownload
                ? String(localized: "Proton-ish has been removed. Steam could not be restored. Reinstall Steam from steampowered.com before using it again.")
                : String(localized: "Proton-ish has been removed.")
            return result.permissionsResetFailed ? [removed, Self.permissionsHint].joined(separator: " ") : removed
        }
    }

    func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }

        let version = AppVersion.bundled
        let captured = await Task.detached(priority: .userInitiated) {
            StatusSnapshot.capture(bundledVersion: version)
        }.value
        snapshot = captured
        AppLog.note(captured)
        await refreshRunnerStorage(cleanTemplates: !captured.installContent.blocksInstallation)
    }

    private(set) var runnerSizes: [String: Int64] = [:]
    private(set) var templateSizes: [String: [CompatTool.Flavor: Int64]] = [:]
    private(set) var templateCleanupFailure: String?
    private(set) var bridgeCopyBytes: Int64 = 0

    func refreshRunnerStorage(
        runners: URL = SupportPaths.runners, libraries: [SteamLibrary] = PrefixStore.libraries(),
        cleanTemplates: Bool = true,
        acquireInstallationLock: @escaping @Sendable () throws -> DeploymentContent.InstallationLock = {
            try DeploymentContent.acquireInstallationLock()
        }
    ) async {
        let known = runnerSizes
        let measured = await Task.detached(priority: .utility) {
            let failures: [StepFailure]
            if cleanTemplates, let lock = try? acquireInstallationLock() {
                defer { lock.release() }
                RunnerInstaller.removeLeftoverRemovals(runners: runners)
                failures = RunnerInstaller.removeStalePrefixTemplates(
                    runners: runners, libraries: libraries, reportBusy: false)
            } else {
                failures = []
            }
            var sizes: [String: Int64] = [:]
            var templates: [String: [CompatTool.Flavor: Int64]] = [:]
            let bridgeCopies = libraries.reduce(Int64(0)) { total, library in
                let folder = library.compatdata.appending(path: SupportPaths.prefixTemplateFolder)
                var info = stat()
                guard lstat(folder.path(percentEncoded: false), &info) == 0,
                    info.st_mode & S_IFMT == S_IFDIR else { return total }
                return total + PrefixStore.directoryBytes(
                    folder.appending(path: SupportPaths.bridgeCacheFolder), metric: .allocated)
            }
            for build in RunnerStore.clonedBuilds(in: runners) {
                sizes[build] = known[build] ?? RunnerStore.cloneSize(forBuild: build, runners: runners)
                templates[build] = libraries.reduce(into: [:]) { totals, library in
                    let folder = library.compatdata.appending(path: SupportPaths.prefixTemplateFolder)
                    var info = stat()
                    guard lstat(folder.path(percentEncoded: false), &info) == 0,
                        info.st_mode & S_IFMT == S_IFDIR else { return }
                    for flavor in CompatTool.Flavor.allCases {
                        let template = SupportPaths.prefixTemplate(forBuild: build, flavor: flavor, in: library)
                        totals[flavor, default: 0] += PrefixStore.directoryBytes(template, metric: .allocated)
                    }
                }
            }
            return (sizes, templates, failures, bridgeCopies)
        }.value
        runnerSizes = measured.0
        templateSizes = measured.1
        templateCleanupFailure = measured.2.isEmpty ? nil : measured.2.map(\.detail).joined(separator: "\n")
        bridgeCopyBytes = measured.3
    }
}
