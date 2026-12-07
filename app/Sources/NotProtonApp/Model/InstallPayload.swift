// Deploys core NotProton components into the copy of CrossOver that NotProton deploys to the Steam location

import Foundation

enum InstallPayload {
    static let step = String(localized: "Find Proton-ish's components")

    struct Located: Sendable {
        let dylib: URL
        let overlayShim: URL
        let pluginHost: URL
        let iconmaker: URL
        let appinfo: URL
        let highballEnv: URL
        let highballDB: URL
        let highballEngines: URL
        let ownlaunch: URL
        let run: URL
        let builtAt: Int64

        let signatures: [URL]
        let fontsRoot: URL
        let fonts: [String]
    }

    static func root(in bundle: Bundle = .module) throws -> URL {
        guard let url = bundle.url(forResource: "payload", withExtension: nil) else {
            throw StepFailure(
                step: step,
                detail: String(localized: "This build of Proton-ish carries no components at all.")
            )
        }
        return url
    }

    // A manifest for every Highball build Proton-ish supports, and Apple's licence text for D3DMetal
    static var highballEngineFiles: [String] {
        SupportedRunners.all.filter { $0.runtime == .highball }.map { "\($0.bundleVersion).json" }
            + ["d3dmetal-license.txt"]
    }

    static func locate(in bundle: Bundle = .module) throws -> Located {
        try locate(root: try root(in: bundle))
    }

    static func locate(root: URL) throws -> Located {
        let files = FileManager.default

        let dylib = root.appending(path: SupportPaths.dylibName)
        let shim = root.appending(path: "overlay-shim.dylib")
        let pluginHost = root.appending(path: "plugin-host.dylib")
        let iconmaker = root.appending(path: "iconmaker")
        let appinfo = root.appending(path: "appinfo")
        let highballEnv = root.appending(path: "highball-env")
        let highballDB = root.appending(path: "highball-db.json")
        let highballEngines = root.appending(path: "highball-engines")
        let ownlaunch = root.appending(path: "ownlaunch")
        let run = root.appending(path: "run")
        let stamp = try? String(contentsOf: root.appending(path: "build-time"), encoding: .utf8)
        let builtAt = stamp.flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }

        var missing: [String] = []
        if !files.fileExists(atPath: dylib.path(percentEncoded: false)) {
            missing.append(SupportPaths.dylibName)
        }
        if !files.fileExists(atPath: shim.path(percentEncoded: false)) {
            missing.append("overlay-shim.dylib")
        }
        if !files.fileExists(atPath: pluginHost.path(percentEncoded: false)) {
            missing.append("plugin-host.dylib")
        }
        if !files.fileExists(atPath: iconmaker.path(percentEncoded: false)) {
            missing.append("iconmaker")
        }
        if !files.fileExists(atPath: appinfo.path(percentEncoded: false)) {
            missing.append("appinfo")
        }
        if !files.fileExists(atPath: highballEnv.path(percentEncoded: false)) {
            missing.append("highball-env")
        }
        if !files.fileExists(atPath: highballDB.path(percentEncoded: false)) {
            missing.append("highball-db.json")
        }
        for name in highballEngineFiles where !files.fileExists(
            atPath: highballEngines.appending(path: name).path(percentEncoded: false)) {
            missing.append("highball-engines/\(name)")
        }
        if !files.fileExists(atPath: ownlaunch.path(percentEncoded: false)) {
            missing.append("ownlaunch")
        }
        if !files.fileExists(atPath: run.path(percentEncoded: false)) { missing.append("run") }
        if (builtAt ?? 0) <= 0 { missing.append("build-time") }

        let signatureDir = root.appending(path: "signatures/macos.arm64")
        let signatures = ((try? files.contentsOfDirectory(
            at: signatureDir, includingPropertiesForKeys: nil
        )) ?? []).filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        if signatures.isEmpty { missing.append("signatures/macos.arm64/*.json") }

        let fontsRoot = root.appending(path: "fonts")
        let fonts = (files.subpaths(atPath: fontsRoot.path(percentEncoded: false)) ?? [])
            .filter { $0.hasSuffix(".ttf") || $0.hasSuffix(".ttc") }.sorted()
        if fonts.isEmpty { missing.append("fonts") }

        guard missing.isEmpty, let builtAt, builtAt > 0 else {
            throw StepFailure(
                step: step,
                detail: String(localized: "These components are missing: \(missing.joined(separator: ", ")). Run make app-payload and build the app again.")
            )
        }

        return Located(
            dylib: dylib, overlayShim: shim, pluginHost: pluginHost, iconmaker: iconmaker,
            appinfo: appinfo, highballEnv: highballEnv, highballDB: highballDB, highballEngines: highballEngines,
            ownlaunch: ownlaunch, run: run, builtAt: builtAt, signatures: signatures,
            fontsRoot: fontsRoot, fonts: fonts
        )
    }
}
