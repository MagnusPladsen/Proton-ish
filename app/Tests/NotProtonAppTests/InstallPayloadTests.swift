import Foundation
import Testing

@testable import NotProtonApp

@Suite("Install payload")
struct InstallPayloadTests {

    private func stage(_ root: URL, dylib: Bool = true, shim: Bool = true, host: Bool = true, iconmaker: Bool = true, appinfo: Bool = true, ownlaunch: Bool = true, highballEnv: Bool = true, highballDB: Bool = true, highballEngines: Bool = true, signatures: [String] = ["1788400362.json"], fonts: [String] = ["arial.ttf"]) throws {
        let files = FileManager.default
        let signatureDir = root.appending(path: "signatures/macos.arm64")
        try files.createDirectory(at: signatureDir, withIntermediateDirectories: true)
        if dylib { try Data("dylib".utf8).write(to: root.appending(path: SupportPaths.dylibName)) }
        if shim { try Data("shim".utf8).write(to: root.appending(path: "overlay-shim.dylib")) }
        if host { try Data("host".utf8).write(to: root.appending(path: "plugin-host.dylib")) }
        if iconmaker { try Data("iconmaker".utf8).write(to: root.appending(path: "iconmaker")) }
        if appinfo { try Data("appinfo".utf8).write(to: root.appending(path: "appinfo")) }
        if highballEnv { try Data("highball-env".utf8).write(to: root.appending(path: "highball-env")) }
        if highballDB { try Data("{}".utf8).write(to: root.appending(path: "highball-db.json")) }
        if highballEngines {
            let engines = root.appending(path: "highball-engines")
            try files.createDirectory(at: engines, withIntermediateDirectories: true)
            for name in InstallPayload.highballEngineFiles { try Data("{}".utf8).write(to: engines.appending(path: name)) }
        }
        if ownlaunch { try Data("ownlaunch".utf8).write(to: root.appending(path: "ownlaunch")) }
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: root.appending(path: "run"))
        try Data("100\n".utf8).write(to: root.appending(path: "build-time"))
        for name in signatures {
            try Data("{}".utf8).write(to: signatureDir.appending(path: name))
        }
        for name in fonts {
            let font = root.appending(path: "fonts/\(name)")
            try files.createDirectory(at: font.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("font".utf8).write(to: font)
        }
    }

    @Test("The shipped app carries a payload staged by make")
    func shippedPayloadIsStaged() throws {
        let located = try InstallPayload.locate()

        #expect(located.dylib.lastPathComponent == "protonish.dylib")
        #expect(located.overlayShim.lastPathComponent == "overlay-shim.dylib")
        #expect(located.pluginHost.lastPathComponent == "plugin-host.dylib")
        #expect(located.appinfo.lastPathComponent == "appinfo")
        #expect(located.highballEnv.lastPathComponent == "highball-env")
        #expect(located.highballDB.lastPathComponent == "highball-db.json")
        #expect(located.highballEngines.lastPathComponent == "highball-engines")
        #expect(located.ownlaunch.lastPathComponent == "ownlaunch")
        #expect(!located.signatures.isEmpty)
        #expect(located.fonts.contains("arial.ttf"))
        #expect(located.fonts.contains("alt/arial.ttf"))

        // A real fat dylib, not a placeholder: an install that copied a stub would
        // deploy something dyld refuses at launch.
        let size = try FileManager.default.attributesOfItem(
            atPath: located.dylib.path(percentEncoded: false)
        )[.size] as? Int
        #expect((size ?? 0) > 100_000, "the staged dylib is too small to be the built one")

        let architectures = try Shell.run("/usr/bin/lipo", ["-info", located.dylib.path(percentEncoded: false)])
        #expect(architectures.stdout.contains("arm64"))
        #expect(architectures.stdout.contains("x86_64"))
    }

    @Test("Every signature database in the payload is found, in a stable order")
    func findsAllSignatureDatabases() throws {
        let root = try scratchDirectory("payload")
        defer { try? FileManager.default.removeItem(at: root) }
        try stage(root, signatures: ["1788652215.json", "1788400362.json", "notes.txt"])

        let located = try InstallPayload.locate(root: root)

        #expect(located.signatures.map(\.lastPathComponent) == ["1788400362.json", "1788652215.json"])
    }

    @Test("A payload missing an artifact says which one and how to fix it")
    func reportsMissingArtifacts() throws {
        let root = try scratchDirectory("payload")
        defer { try? FileManager.default.removeItem(at: root) }
        try stage(root, dylib: false)

        do {
            _ = try InstallPayload.locate(root: root)
            Issue.record("a payload with no dylib was accepted")
        } catch let failure as StepFailure {
            #expect(failure.detail.contains("protonish.dylib"))
            #expect(failure.detail.contains("make app-payload"))
            #expect(!failure.detail.contains("overlay-shim.dylib"), "the shim was present and should not be named")
        }
    }

    @Test("A payload with no signature database is refused")
    func refusesPayloadWithoutSignatures() throws {
        let root = try scratchDirectory("payload")
        defer { try? FileManager.default.removeItem(at: root) }
        try stage(root, signatures: [])

        do {
            _ = try InstallPayload.locate(root: root)
            Issue.record("a payload with no signature database was accepted")
        } catch let failure as StepFailure {
            #expect(failure.detail.contains("signatures/macos.arm64"))
        }
    }

    @Test("An empty payload names every missing artifact")
    func reportsEverythingMissing() throws {
        let root = try scratchDirectory("payload")
        defer { try? FileManager.default.removeItem(at: root) }
        try stage(root, dylib: false, shim: false, iconmaker: false, appinfo: false, ownlaunch: false, highballEnv: false, highballDB: false, highballEngines: false, signatures: [], fonts: [])

        do {
            _ = try InstallPayload.locate(root: root)
            Issue.record("an empty payload was accepted")
        } catch let failure as StepFailure {
            #expect(failure.detail.contains("protonish.dylib"))
            #expect(failure.detail.contains("overlay-shim.dylib"))
            #expect(failure.detail.contains("iconmaker"))
            #expect(failure.detail.contains("appinfo"))
            #expect(failure.detail.contains("highball-env"))
            #expect(failure.detail.contains("highball-db.json"))
            #expect(failure.detail.contains("highball-engines/x64-crossover26.3-r19.json"))
            #expect(failure.detail.contains("highball-engines/d3dmetal-license.txt"))
            #expect(failure.detail.contains("ownlaunch"))
            #expect(failure.detail.contains("signatures/macos.arm64"))
            #expect(failure.detail.contains("fonts"))
        }
    }

    @Test("A missing script or invalid build timestamp cannot be installed")
    func refusesIncompleteBuildMetadata() throws {
        let root = try scratchDirectory("payload-build")
        defer { try? FileManager.default.removeItem(at: root) }
        try stage(root)
        try Data("not a timestamp".utf8).write(to: root.appending(path: "build-time"))
        #expect(throws: StepFailure.self) { try InstallPayload.locate(root: root) }
        try Data("100".utf8).write(to: root.appending(path: "build-time"))
        try FileManager.default.removeItem(at: root.appending(path: "run"))
        #expect(throws: StepFailure.self) { try InstallPayload.locate(root: root) }
    }
}
