import Foundation

/// A thread-safe wrapper that routes calls to either LiveBrewRunner or DemoBrewRunner.
final class SwitchableBrewRunner: BrewExecutable, @unchecked Sendable {
    private let lock = NSLock()
    private var _active: BrewExecutable

    init(_ initial: BrewExecutable) {
        self._active = initial
    }

    var active: BrewExecutable {
        get { lock.withLock { _active } }
        set { lock.withLock { _active = newValue } }
    }

    var brewPath: String { active.brewPath }
    var prefixPath: String { active.prefixPath }

    func run(args: [String]) async throws -> BrewCommandOutput {
        try await active.run(args: args)
    }

    func stream(
        args: [String],
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (handle: BrewRunningHandle, completion: Task<Int32, Error>) {
        try await active.stream(args: args, onLine: onLine)
    }
}

private final class DemoRunningHandle: BrewRunningHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false

    var isCancelled: Bool {
        lock.withLock { _cancelled }
    }

    func cancel() {
        lock.withLock { _cancelled = true }
    }
}

private struct DemoFormula: Sendable {
    var name: String
    var fullName: String
    var tap: String
    var desc: String
    var homepage: String
    var license: String
    var version: String
    var availableVersion: String?
    var installedOnRequest: Bool
    var pinned: Bool
    var dependencies: [String]
    var caveats: String?
    var diskSizeBytes: Int64
}

private struct DemoCask: Sendable {
    var token: String
    var fullToken: String
    var displayName: String
    var tap: String
    var desc: String
    var homepage: String
    var version: String
    var availableVersion: String?
    var caveats: String?
    var diskSizeBytes: Int64
    var autoUpdates: Bool
}

private struct DemoService: Sendable {
    var name: String
    var status: String
    var user: String?
    var file: String
    var exitCode: Int?
}

private struct DemoTap: Sendable {
    var name: String
    var official: Bool
    var path: String
    var formulaCount: Int
    var caskCount: Int
}

/// Offline in-memory Homebrew simulator used in Demo Mode so every feature can be exercised
/// without requiring Homebrew to be installed on the host machine.
final class DemoBrewRunner: BrewExecutable, @unchecked Sendable {
    let brewPath = "/opt/homebrew/bin/brew (Demo)"
    let prefixPath = "/opt/homebrew"

    private let lock = NSLock()
    private var formulae: [DemoFormula]
    private var casks: [DemoCask]
    private var services: [DemoService]
    private var taps: [DemoTap]
    private var _cacheSizeBytes: Int64 = 342_500_000

    init() {
        self.formulae = DemoData.initialFormulae
        self.casks = DemoData.initialCasks
        self.services = DemoData.initialServices
        self.taps = DemoData.initialTaps
    }

    var cacheSizeBytes: Int64 {
        lock.withLock { _cacheSizeBytes }
    }

    var diskSizesByID: [String: (path: String, size: Int64)] {
        lock.withLock {
            var map: [String: (path: String, size: Int64)] = [:]
            for f in formulae {
                map["formula:\(f.name)"] = ("\(prefixPath)/Cellar/\(f.name)/\(f.version)", f.diskSizeBytes)
            }
            for c in casks {
                map["cask:\(c.token)"] = ("\(prefixPath)/Caskroom/\(c.token)/\(c.version)", c.diskSizeBytes)
            }
            return map
        }
    }

    func discoveredApps() -> [DiscoveredApp] {
        let installedCasks = lock.withLock { Set(casks.map(\.token)) }
        return DemoData.sampleApps.map { app in
            let managed = app.matchedCaskToken.map { installedCasks.contains($0) } ?? false
            return DiscoveredApp(
                id: app.id,
                name: app.name,
                bundleIdentifier: app.bundleIdentifier,
                version: app.version,
                path: app.path,
                architecture: app.architecture,
                matchedCaskToken: app.matchedCaskToken,
                isManagedByBrew: managed
            )
        }
    }

    func run(args: [String]) async throws -> BrewCommandOutput {
        guard let first = args.first else {
            return BrewCommandOutput(stdout: "", stderr: "", exitCode: 0)
        }
        switch first {
        case "--version":
            return BrewCommandOutput(stdout: "Homebrew 4.4.22\n", stderr: "", exitCode: 0)
        case "info":
            return BrewCommandOutput(stdout: buildInfoJSON(), stderr: "", exitCode: 0)
        case "outdated":
            let greedy = args.contains("--greedy")
            return BrewCommandOutput(stdout: buildOutdatedJSON(greedy: greedy), stderr: "", exitCode: 0)
        case "services":
            return BrewCommandOutput(stdout: buildServicesJSON(), stderr: "", exitCode: 0)
        case "tap-info":
            return BrewCommandOutput(stdout: buildTapsJSON(), stderr: "", exitCode: 0)
        default:
            return BrewCommandOutput(stdout: "", stderr: "", exitCode: 0)
        }
    }

    func stream(
        args: [String],
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> (handle: BrewRunningHandle, completion: Task<Int32, Error>) {
        let handle = DemoRunningHandle()
        let lines = prepareAndApplyMutation(args: args)

        let task = Task.detached(priority: .userInitiated) { () throws -> Int32 in
            for line in lines {
                if handle.isCancelled {
                    onLine("==> Demo operation cancelled.")
                    return 130
                }
                onLine(line)
                try? await Task.sleep(for: .milliseconds(70))
            }
            return 0
        }
        return (handle, task)
    }

    // MARK: - JSON Builders

    private func buildInfoJSON() -> String {
        let (fList, cList) = lock.withLock { (formulae, casks) }
        let formulaDicts: [[String: Any]] = fList.map { f in
            var d: [String: Any] = [
                "name": f.name,
                "full_name": f.fullName,
                "tap": f.tap,
                "desc": f.desc,
                "homepage": f.homepage,
                "license": f.license,
                "versions": ["stable": f.availableVersion ?? f.version],
                "installed": [["version": f.version, "installed_on_request": f.installedOnRequest]],
                "dependencies": f.dependencies,
                "pinned": f.pinned
            ]
            if let caveats = f.caveats {
                d["caveats"] = caveats
            }
            return d
        }
        let caskDicts: [[String: Any]] = cList.map { c in
            var d: [String: Any] = [
                "token": c.token,
                "full_token": c.fullToken,
                "name": [c.displayName],
                "tap": c.tap,
                "desc": c.desc,
                "homepage": c.homepage,
                "version": c.availableVersion ?? c.version,
                "installed": c.version
            ]
            if let caveats = c.caveats {
                d["caveats"] = caveats
            }
            return d
        }
        let root: [String: Any] = ["formulae": formulaDicts, "casks": caskDicts]
        return jsonString(root)
    }

    private func buildOutdatedJSON(greedy: Bool) -> String {
        let (fList, cList) = lock.withLock { (formulae, casks) }
        let outdatedFormulae: [[String: Any]] = fList.compactMap { f in
            guard let next = f.availableVersion, next != f.version else { return nil }
            return [
                "name": f.name,
                "installed_versions": [f.version],
                "current_version": next,
                "pinned": f.pinned
            ]
        }
        let outdatedCasks: [[String: Any]] = cList.compactMap { c in
            guard let next = c.availableVersion, next != c.version else { return nil }
            if c.autoUpdates && !greedy { return nil }
            return [
                "name": c.token,
                "installed_versions": [c.version],
                "current_version": next
            ]
        }
        let root: [String: Any] = ["formulae": outdatedFormulae, "casks": outdatedCasks]
        return jsonString(root)
    }

    private func buildServicesJSON() -> String {
        let list = lock.withLock { services }
        let arr: [[String: Any]] = list.map { s in
            var d: [String: Any] = [
                "name": s.name,
                "status": s.status,
                "file": s.file
            ]
            if let user = s.user { d["user"] = user }
            if let exitCode = s.exitCode { d["exit_code"] = exitCode }
            return d
        }
        return jsonString(arr)
    }

    private func buildTapsJSON() -> String {
        let list = lock.withLock { taps }
        let arr: [[String: Any]] = list.map { t in
            [
                "name": t.name,
                "official": t.official,
                "path": t.path,
                "formula_names": (0..<t.formulaCount).map { "f\($0)" },
                "cask_tokens": (0..<t.caskCount).map { "c\($0)" }
            ]
        }
        return jsonString(arr)
    }

    private func jsonString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    // MARK: - Mutation Simulation

    private func prepareAndApplyMutation(args: [String]) -> [String] {
        guard let command = args.first else { return ["[Demo] No command specified."] }
        let nonFlags = args.dropFirst().filter { !$0.hasPrefix("-") }
        let isCask = args.contains("--cask")
        let isAdopt = args.contains("--adopt")
        let isZap = args.contains("--zap")
        let isGreedy = args.contains("--greedy")

        switch command {
        case "install":
            guard let target = nonFlags.first else { return ["[Demo] Missing package name."] }
            let catalogMatch = DemoData.catalogEntries.first { $0.name == target && ($0.kind == (isCask ? .cask : .formula)) }
                ?? DemoData.catalogEntries.first { $0.name == target }
            lock.withLock {
                if isCask {
                    if !casks.contains(where: { $0.token == target }) {
                        casks.append(DemoCask(
                            token: target,
                            fullToken: target,
                            displayName: catalogMatch?.name.capitalized ?? target,
                            tap: catalogMatch?.tap ?? "homebrew/cask",
                            desc: catalogMatch?.description ?? "Installed in Demo Mode.",
                            homepage: catalogMatch?.homepage ?? "https://formulae.brew.sh/cask/\(target)",
                            version: catalogMatch?.version ?? "1.0.0",
                            availableVersion: nil,
                            caveats: nil,
                            diskSizeBytes: 84_000_000,
                            autoUpdates: false
                        ))
                    }
                } else {
                    if !formulae.contains(where: { $0.name == target }) {
                        formulae.append(DemoFormula(
                            name: target,
                            fullName: target,
                            tap: catalogMatch?.tap ?? "homebrew/core",
                            desc: catalogMatch?.description ?? "Installed in Demo Mode.",
                            homepage: catalogMatch?.homepage ?? "https://formulae.brew.sh/formula/\(target)",
                            license: "MIT",
                            version: catalogMatch?.version ?? "1.0.0",
                            availableVersion: nil,
                            installedOnRequest: true,
                            pinned: false,
                            dependencies: [],
                            caveats: nil,
                            diskSizeBytes: 12_400_000
                        ))
                    }
                }
            }
            if isAdopt {
                return [
                    "==> [Demo Mode] Adopting existing application as cask '\(target)'...",
                    "==> Verifying bundle checksum and linking Caskroom entry",
                    "==> \(target) is now managed by Taproom (simulated offline)."
                ]
            }
            return [
                "==> [Demo Mode] Fetching \(isCask ? "cask" : "formula") \(target)...",
                "==> Pouring \(target)--\(catalogMatch?.version ?? "1.0.0").arm64_sequoia.bottle.tar.gz",
                "==> Summary: \(prefixPath)/\(isCask ? "Caskroom" : "Cellar")/\(target) (simulated offline)",
                "==> Done!"
            ]

        case "upgrade":
            var upgraded: [String] = []
            lock.withLock {
                if let target = nonFlags.first {
                    if isCask {
                        if let idx = casks.firstIndex(where: { $0.token == target }), let next = casks[idx].availableVersion {
                            casks[idx].version = next
                            casks[idx].availableVersion = nil
                            upgraded.append("\(target) -> \(next)")
                        }
                    } else if let idx = formulae.firstIndex(where: { $0.name == target }), let next = formulae[idx].availableVersion {
                        formulae[idx].version = next
                        formulae[idx].availableVersion = nil
                        upgraded.append("\(target) -> \(next)")
                    }
                } else {
                    for idx in formulae.indices where !formulae[idx].pinned {
                        if let next = formulae[idx].availableVersion {
                            upgraded.append("\(formulae[idx].name) \(formulae[idx].version) -> \(next)")
                            formulae[idx].version = next
                            formulae[idx].availableVersion = nil
                        }
                    }
                    for idx in casks.indices {
                        if casks[idx].autoUpdates && !isGreedy { continue }
                        if let next = casks[idx].availableVersion {
                            upgraded.append("\(casks[idx].token) \(casks[idx].version) -> \(next)")
                            casks[idx].version = next
                            casks[idx].availableVersion = nil
                        }
                    }
                }
            }
            if upgraded.isEmpty {
                return ["==> [Demo Mode] Everything is already up to date."]
            }
            var out = ["==> [Demo Mode] Upgrading \(upgraded.count) outdated package(s)..."]
            for item in upgraded {
                out.append("==> Upgrading \(item)")
                out.append("==> Pouring bottle and relinking binaries...")
            }
            out.append("==> Upgrade complete (simulated offline).")
            return out

        case "uninstall":
            guard let target = nonFlags.first else { return ["[Demo] Missing package name."] }
            lock.withLock {
                if isCask {
                    casks.removeAll { $0.token == target }
                } else {
                    formulae.removeAll { $0.name == target }
                    services.removeAll { $0.name == target }
                }
            }
            var out = ["==> [Demo Mode] Uninstalling \(target)..."]
            if isZap {
                out.append("==> Removing associated preferences, caches, and support files (--zap)")
            }
            out.append("==> Removed \(target) (simulated offline).")
            return out

        case "pin":
            guard let target = nonFlags.first else { return ["[Demo] Missing formula name."] }
            lock.withLock {
                if let idx = formulae.firstIndex(where: { $0.name == target }) {
                    formulae[idx].pinned = true
                }
            }
            return ["==> [Demo Mode] Pinned \(target)."]

        case "unpin":
            guard let target = nonFlags.first else { return ["[Demo] Missing formula name."] }
            lock.withLock {
                if let idx = formulae.firstIndex(where: { $0.name == target }) {
                    formulae[idx].pinned = false
                }
            }
            return ["==> [Demo Mode] Unpinned \(target)."]

        case "services":
            guard nonFlags.count >= 2 else { return ["[Demo] Service action completed."] }
            let action = nonFlags[0]
            let target = nonFlags[1]
            let newStatus: String
            switch action {
            case "start", "restart": newStatus = "started"
            case "stop": newStatus = "stopped"
            default: newStatus = "stopped"
            }
            lock.withLock {
                if let idx = services.firstIndex(where: { $0.name == target }) {
                    services[idx].status = newStatus
                    services[idx].user = newStatus == "started" ? "demo" : nil
                    services[idx].exitCode = newStatus == "started" ? 0 : nil
                }
            }
            return [
                "==> [Demo Mode] brew services \(action) \(target)",
                "==> Successfully \(action == "stop" ? "stopped" : "started") '\(target)' (simulated offline)."
            ]

        case "tap":
            guard let target = nonFlags.first else { return ["[Demo] Missing tap name."] }
            lock.withLock {
                if !taps.contains(where: { $0.name == target }) {
                    taps.append(DemoTap(
                        name: target,
                        official: false,
                        path: "\(prefixPath)/Library/Taps/\(target)",
                        formulaCount: 4,
                        caskCount: 2
                    ))
                }
            }
            return [
                "==> [Demo Mode] Tapping \(target)...",
                "==> Tapped 4 formulae and 2 casks (simulated offline)."
            ]

        case "untap":
            guard let target = nonFlags.first else { return ["[Demo] Missing tap name."] }
            lock.withLock {
                taps.removeAll { $0.name == target }
            }
            return ["==> [Demo Mode] Untapped \(target) (simulated offline)."]

        case "doctor":
            return [
                "==> [Demo Mode] Running Homebrew diagnostics...",
                "Checking Cellar permissions... OK",
                "Checking PATH configuration... OK",
                "Checking linked formulae and dylibs... OK",
                "Your system is ready to brew. (Simulated offline check)"
            ]

        case "missing":
            return [
                "==> [Demo Mode] Checking installed formulae for missing dependencies...",
                "All 12 installed formulae have their dependencies satisfied."
            ]

        case "cleanup":
            let freed = lock.withLock {
                let bytes = _cacheSizeBytes
                _cacheSizeBytes = 0
                return bytes
            }
            let formatted = ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)
            return [
                "==> [Demo Mode] Pruning cached bottle tarballs and old downloads...",
                "==> Pruned \(formatted) of disk space (simulated offline)."
            ]

        case "autoremove":
            return [
                "==> [Demo Mode] Scanning for orphaned formula dependencies...",
                "==> Nothing to autoremove. All installed dependencies are in use."
            ]

        case "bundle":
            return [
                "==> [Demo Mode] Reading Brewfile entries...",
                "Using homebrew/core",
                "Using homebrew/cask",
                "Using aungmyokyaw/tap",
                "Using git, ripgrep, jq, node, postgresql@17, redis",
                "Using visual-studio-code, ghostty",
                "brew bundle complete! 8 Brewfile dependencies satisfied (simulated offline)."
            ]

        default:
            return ["==> [Demo Mode] Completed '\(args.joined(separator: " "))' (simulated offline)."]
        }
    }
}

enum DemoData {
    fileprivate static let initialFormulae: [DemoFormula] = [
        DemoFormula(
            name: "git", fullName: "git", tap: "homebrew/core",
            desc: "Distributed revision control system",
            homepage: "https://git-scm.com", license: "GPL-2.0-only",
            version: "2.48.1", availableVersion: nil,
            installedOnRequest: true, pinned: false,
            dependencies: ["gettext", "pcre2"], caveats: nil, diskSizeBytes: 58_400_000
        ),
        DemoFormula(
            name: "ripgrep", fullName: "ripgrep", tap: "homebrew/core",
            desc: "Search tool like grep and The Silver Searcher",
            homepage: "https://github.com/BurntSushi/ripgrep", license: "Unlicense",
            version: "14.1.0", availableVersion: "14.1.1",
            installedOnRequest: true, pinned: false,
            dependencies: ["pcre2"], caveats: nil, diskSizeBytes: 6_800_000
        ),
        DemoFormula(
            name: "jq", fullName: "jq", tap: "homebrew/core",
            desc: "Lightweight and flexible command-line JSON processor",
            homepage: "https://jqlang.github.io/jq/", license: "MIT",
            version: "1.7.1", availableVersion: "1.8.0",
            installedOnRequest: true, pinned: false,
            dependencies: ["oniguruma"], caveats: nil, diskSizeBytes: 2_300_000
        ),
        DemoFormula(
            name: "fd", fullName: "fd", tap: "homebrew/core",
            desc: "Simple, fast and user-friendly alternative to find",
            homepage: "https://github.com/sharkdp/fd", license: "MIT",
            version: "10.2.0", availableVersion: nil,
            installedOnRequest: true, pinned: false,
            dependencies: [], caveats: nil, diskSizeBytes: 4_100_000
        ),
        DemoFormula(
            name: "bat", fullName: "bat", tap: "homebrew/core",
            desc: "Clone of cat(1) with syntax highlighting and Git integration",
            homepage: "https://github.com/sharkdp/bat", license: "MIT",
            version: "0.25.0", availableVersion: nil,
            installedOnRequest: true, pinned: false,
            dependencies: ["oniguruma"], caveats: nil, diskSizeBytes: 7_900_000
        ),
        DemoFormula(
            name: "node", fullName: "node", tap: "homebrew/core",
            desc: "Open-source, cross-platform JavaScript runtime environment",
            homepage: "https://nodejs.org/", license: "MIT",
            version: "22.12.0", availableVersion: "22.14.0",
            installedOnRequest: true, pinned: false,
            dependencies: ["openssl@3", "sqlite"], caveats: nil, diskSizeBytes: 94_200_000
        ),
        DemoFormula(
            name: "python@3.13", fullName: "python@3.13", tap: "homebrew/core",
            desc: "Interpreted, interactive, object-oriented programming language",
            homepage: "https://www.python.org/", license: "Python-2.0",
            version: "3.13.1", availableVersion: nil,
            installedOnRequest: true, pinned: true,
            dependencies: ["openssl@3", "sqlite"],
            caveats: "Python is installed as /opt/homebrew/bin/python3.",
            diskSizeBytes: 71_500_000
        ),
        DemoFormula(
            name: "postgresql@17", fullName: "postgresql@17", tap: "homebrew/core",
            desc: "Object-relational database system",
            homepage: "https://www.postgresql.org/", license: "PostgreSQL",
            version: "17.2", availableVersion: nil,
            installedOnRequest: true, pinned: false,
            dependencies: ["openssl@3"],
            caveats: "To start postgresql@17 now and restart at login:\n  brew services start postgresql@17",
            diskSizeBytes: 112_000_000
        ),
        DemoFormula(
            name: "redis", fullName: "redis", tap: "homebrew/core",
            desc: "Persistent key-value database, with built-in net interface",
            homepage: "https://redis.io/", license: "RSALv2",
            version: "7.4.2", availableVersion: nil,
            installedOnRequest: true, pinned: false,
            dependencies: ["openssl@3"],
            caveats: "To start redis now and restart at login:\n  brew services start redis",
            diskSizeBytes: 18_400_000
        ),
        DemoFormula(
            name: "nginx", fullName: "nginx", tap: "homebrew/core",
            desc: "HTTP(S) server and reverse proxy, and IMAP/POP3 proxy server",
            homepage: "https://nginx.org/", license: "BSD-2-Clause",
            version: "1.27.3", availableVersion: nil,
            installedOnRequest: true, pinned: false,
            dependencies: ["openssl@3", "pcre2"], caveats: nil, diskSizeBytes: 11_200_000
        ),
        DemoFormula(
            name: "openssl@3", fullName: "openssl@3", tap: "homebrew/core",
            desc: "Cryptography and SSL/TLS Toolkit",
            homepage: "https://openssl-library.org", license: "Apache-2.0",
            version: "3.4.0", availableVersion: nil,
            installedOnRequest: false, pinned: false,
            dependencies: [], caveats: nil, diskSizeBytes: 34_600_000
        ),
        DemoFormula(
            name: "pcre2", fullName: "pcre2", tap: "homebrew/core",
            desc: "Perl compatible regular expressions library with a new API",
            homepage: "https://www.pcre.org/", license: "BSD-3-Clause",
            version: "10.44", availableVersion: nil,
            installedOnRequest: false, pinned: false,
            dependencies: [], caveats: nil, diskSizeBytes: 8_900_000
        ),
        DemoFormula(
            name: "oniguruma", fullName: "oniguruma", tap: "homebrew/core",
            desc: "Regular expressions library",
            homepage: "https://github.com/kkos/oniguruma/", license: "BSD-2-Clause",
            version: "6.9.9", availableVersion: nil,
            installedOnRequest: false, pinned: false,
            dependencies: [], caveats: nil, diskSizeBytes: 2_100_000
        ),
        DemoFormula(
            name: "sqlite", fullName: "sqlite", tap: "homebrew/core",
            desc: "Command-line interface for SQLite",
            homepage: "https://sqlite.org/index.html", license: "blessing",
            version: "3.47.2", availableVersion: nil,
            installedOnRequest: false, pinned: false,
            dependencies: [], caveats: nil, diskSizeBytes: 5_400_000
        ),
        DemoFormula(
            name: "gettext", fullName: "gettext", tap: "homebrew/core",
            desc: "GNU internationalization (i18n) and localization (l10n) library",
            homepage: "https://www.gnu.org/software/gettext/", license: "GPL-3.0-or-later",
            version: "0.23.1", availableVersion: nil,
            installedOnRequest: false, pinned: false,
            dependencies: [], caveats: nil, diskSizeBytes: 24_700_000
        )
    ]

    fileprivate static let initialCasks: [DemoCask] = [
        DemoCask(
            token: "visual-studio-code", fullToken: "visual-studio-code",
            displayName: "Visual Studio Code", tap: "homebrew/cask",
            desc: "Open-source code editor",
            homepage: "https://code.visualstudio.com/",
            version: "1.96.2", availableVersion: "1.97.2",
            caveats: nil, diskSizeBytes: 428_000_000, autoUpdates: true
        ),
        DemoCask(
            token: "ghostty", fullToken: "ghostty",
            displayName: "Ghostty", tap: "homebrew/cask",
            desc: "Terminal emulator that uses platform-native UI and GPU acceleration",
            homepage: "https://ghostty.org/",
            version: "1.1.2", availableVersion: "1.1.3",
            caveats: nil, diskSizeBytes: 92_000_000, autoUpdates: false
        )
    ]

    fileprivate static let initialServices: [DemoService] = [
        DemoService(
            name: "postgresql@17", status: "started", user: "demo",
            file: "~/Library/LaunchAgents/homebrew.mxcl.postgresql@17.plist", exitCode: 0
        ),
        DemoService(
            name: "redis", status: "started", user: "demo",
            file: "~/Library/LaunchAgents/homebrew.mxcl.redis.plist", exitCode: 0
        ),
        DemoService(
            name: "nginx", status: "stopped", user: nil,
            file: "~/Library/LaunchAgents/homebrew.mxcl.nginx.plist", exitCode: nil
        )
    ]

    fileprivate static let initialTaps: [DemoTap] = [
        DemoTap(name: "homebrew/core", official: true, path: "/opt/homebrew/Library/Taps/homebrew/homebrew-core", formulaCount: 7420, caskCount: 0),
        DemoTap(name: "homebrew/cask", official: true, path: "/opt/homebrew/Library/Taps/homebrew/homebrew-cask", formulaCount: 0, caskCount: 7180),
        DemoTap(name: "aungmyokyaw/tap", official: false, path: "/opt/homebrew/Library/Taps/aungmyokyaw/homebrew-tap", formulaCount: 3, caskCount: 6)
    ]

    static let sampleApps: [DiscoveredApp] = [
        DiscoveredApp(
            id: "/Applications/Visual Studio Code.app",
            name: "Visual Studio Code",
            bundleIdentifier: "com.microsoft.VSCode",
            version: "1.96.2",
            path: "/Applications/Visual Studio Code.app",
            architecture: .arm64,
            matchedCaskToken: "visual-studio-code",
            isManagedByBrew: true
        ),
        DiscoveredApp(
            id: "/Applications/Ghostty.app",
            name: "Ghostty",
            bundleIdentifier: "com.mitchellh.ghostty",
            version: "1.1.2",
            path: "/Applications/Ghostty.app",
            architecture: .arm64,
            matchedCaskToken: "ghostty",
            isManagedByBrew: true
        ),
        DiscoveredApp(
            id: "/Applications/Raycast.app",
            name: "Raycast",
            bundleIdentifier: "com.raycast.macos",
            version: "1.88.0",
            path: "/Applications/Raycast.app",
            architecture: .universal,
            matchedCaskToken: "raycast",
            isManagedByBrew: false
        ),
        DiscoveredApp(
            id: "/Applications/Docker.app",
            name: "Docker Desktop",
            bundleIdentifier: "com.docker.docker",
            version: "4.37.2",
            path: "/Applications/Docker.app",
            architecture: .arm64,
            matchedCaskToken: "docker",
            isManagedByBrew: false
        ),
        DiscoveredApp(
            id: "/Applications/Postman.app",
            name: "Postman",
            bundleIdentifier: "com.postmanlabs.mac",
            version: "11.28.0",
            path: "/Applications/Postman.app",
            architecture: .x86_64,
            matchedCaskToken: "postman",
            isManagedByBrew: false
        ),
        DiscoveredApp(
            id: "/Applications/Slack.app",
            name: "Slack",
            bundleIdentifier: "com.tinyspeck.slackmacgap",
            version: "4.41.105",
            path: "/Applications/Slack.app",
            architecture: .universal,
            matchedCaskToken: "slack",
            isManagedByBrew: false
        ),
        DiscoveredApp(
            id: "/Applications/LegacyDB.app",
            name: "LegacyDB Viewer",
            bundleIdentifier: "example.legacydb",
            version: "2.4.0",
            path: "/Applications/LegacyDB.app",
            architecture: .x86_64,
            matchedCaskToken: nil,
            isManagedByBrew: false
        )
    ]

    static let catalogEntries: [CatalogEntry] = [
        CatalogEntry(id: "formula:git", name: "git", fullName: "git", kind: .formula, version: "2.48.1", tap: "homebrew/core", description: "Distributed revision control system", homepage: "https://git-scm.com"),
        CatalogEntry(id: "formula:ripgrep", name: "ripgrep", fullName: "ripgrep", kind: .formula, version: "14.1.1", tap: "homebrew/core", description: "Search tool like grep and The Silver Searcher", homepage: "https://github.com/BurntSushi/ripgrep"),
        CatalogEntry(id: "formula:jq", name: "jq", fullName: "jq", kind: .formula, version: "1.8.0", tap: "homebrew/core", description: "Lightweight and flexible command-line JSON processor", homepage: "https://jqlang.github.io/jq/"),
        CatalogEntry(id: "formula:fd", name: "fd", fullName: "fd", kind: .formula, version: "10.2.0", tap: "homebrew/core", description: "Simple, fast and user-friendly alternative to find", homepage: "https://github.com/sharkdp/fd"),
        CatalogEntry(id: "formula:bat", name: "bat", fullName: "bat", kind: .formula, version: "0.25.0", tap: "homebrew/core", description: "Clone of cat(1) with syntax highlighting and Git integration", homepage: "https://github.com/sharkdp/bat"),
        CatalogEntry(id: "formula:node", name: "node", fullName: "node", kind: .formula, version: "22.14.0", tap: "homebrew/core", description: "Open-source, cross-platform JavaScript runtime environment", homepage: "https://nodejs.org/"),
        CatalogEntry(id: "formula:python@3.13", name: "python@3.13", fullName: "python@3.13", kind: .formula, version: "3.13.1", tap: "homebrew/core", description: "Interpreted, interactive, object-oriented programming language", homepage: "https://www.python.org/"),
        CatalogEntry(id: "formula:postgresql@17", name: "postgresql@17", fullName: "postgresql@17", kind: .formula, version: "17.2", tap: "homebrew/core", description: "Object-relational database system", homepage: "https://www.postgresql.org/"),
        CatalogEntry(id: "formula:redis", name: "redis", fullName: "redis", kind: .formula, version: "7.4.2", tap: "homebrew/core", description: "Persistent key-value database, with built-in net interface", homepage: "https://redis.io/"),
        CatalogEntry(id: "formula:nginx", name: "nginx", fullName: "nginx", kind: .formula, version: "1.27.3", tap: "homebrew/core", description: "HTTP(S) server and reverse proxy", homepage: "https://nginx.org/"),
        CatalogEntry(id: "formula:wget", name: "wget", fullName: "wget", kind: .formula, version: "1.25.0", tap: "homebrew/core", description: "Internet file retriever", homepage: "https://www.gnu.org/software/wget/"),
        CatalogEntry(id: "formula:tmux", name: "tmux", fullName: "tmux", kind: .formula, version: "3.5a", tap: "homebrew/core", description: "Terminal multiplexer", homepage: "https://tmux.github.io/"),
        CatalogEntry(id: "formula:fzf", name: "fzf", fullName: "fzf", kind: .formula, version: "0.57.0", tap: "homebrew/core", description: "Command-line fuzzy finder written in Go", homepage: "https://github.com/junegunn/fzf"),
        CatalogEntry(id: "formula:neovim", name: "neovim", fullName: "neovim", kind: .formula, version: "0.10.3", tap: "homebrew/core", description: "Ambitious Vim-fork focused on extensibility and agility", homepage: "https://neovim.io/"),
        CatalogEntry(id: "formula:starship", name: "starship", fullName: "starship", kind: .formula, version: "1.22.1", tap: "homebrew/core", description: "Cross-shell prompt for astronauts", homepage: "https://starship.rs/"),
        CatalogEntry(id: "formula:gh", name: "gh", fullName: "gh", kind: .formula, version: "2.65.0", tap: "homebrew/core", description: "GitHub command-line tool", homepage: "https://cli.github.com/"),
        CatalogEntry(id: "formula:btop", name: "btop", fullName: "btop", kind: .formula, version: "1.4.0", tap: "homebrew/core", description: "Resource monitor that shows usage and stats for processor, memory, disks, network and processes", homepage: "https://github.com/aristocratos/btop"),
        CatalogEntry(id: "formula:eza", name: "eza", fullName: "eza", kind: .formula, version: "0.20.14", tap: "homebrew/core", description: "Modern, maintained replacement for ls", homepage: "https://github.com/eza-community/eza"),
        CatalogEntry(id: "formula:zoxide", name: "zoxide", fullName: "zoxide", kind: .formula, version: "0.9.6", tap: "homebrew/core", description: "Shell extension to navigate your filesystem faster", homepage: "https://github.com/ajeetdsouza/zoxide"),
        CatalogEntry(id: "formula:uv", name: "uv", fullName: "uv", kind: .formula, version: "0.5.14", tap: "homebrew/core", description: "Extremely fast Python package installer and resolver, written in Rust", homepage: "https://docs.astral.sh/uv/"),
        CatalogEntry(id: "cask:visual-studio-code", name: "visual-studio-code", fullName: "visual-studio-code", kind: .cask, version: "1.97.2", tap: "homebrew/cask", description: "Open-source code editor", homepage: "https://code.visualstudio.com/"),
        CatalogEntry(id: "cask:ghostty", name: "ghostty", fullName: "ghostty", kind: .cask, version: "1.1.3", tap: "homebrew/cask", description: "Terminal emulator with native UI and GPU acceleration", homepage: "https://ghostty.org/"),
        CatalogEntry(id: "cask:raycast", name: "raycast", fullName: "raycast", kind: .cask, version: "1.88.0", tap: "homebrew/cask", description: "Control your tools with a few keystrokes", homepage: "https://raycast.com/"),
        CatalogEntry(id: "cask:docker", name: "docker", fullName: "docker", kind: .cask, version: "4.37.2", tap: "homebrew/cask", description: "App to build and share containerised applications and microservices", homepage: "https://www.docker.com/products/docker-desktop"),
        CatalogEntry(id: "cask:postman", name: "postman", fullName: "postman", kind: .cask, version: "11.28.0", tap: "homebrew/cask", description: "Collaboration platform for API development", homepage: "https://www.postman.com/"),
        CatalogEntry(id: "cask:slack", name: "slack", fullName: "slack", kind: .cask, version: "4.41.105", tap: "homebrew/cask", description: "Team communication and collaboration software", homepage: "https://slack.com/"),
        CatalogEntry(id: "cask:iterm2", name: "iterm2", fullName: "iterm2", kind: .cask, version: "3.5.11", tap: "homebrew/cask", description: "Terminal emulator as alternative to Apple's Terminal app", homepage: "https://iterm2.com/")
    ]

    static let sampleOperationHistory: [OperationRecord] = [
        OperationRecord(
            id: UUID(),
            title: "Upgrade git",
            args: ["upgrade", "git"],
            succeeded: true,
            statusSummary: "Succeeded",
            finishedAt: Date().addingTimeInterval(-3600 * 3),
            durationSeconds: 4.2
        ),
        OperationRecord(
            id: UUID(),
            title: "Service start postgresql@17",
            args: ["services", "start", "postgresql@17"],
            succeeded: true,
            statusSummary: "Succeeded",
            finishedAt: Date().addingTimeInterval(-3600 * 14),
            durationSeconds: 1.1
        ),
        OperationRecord(
            id: UUID(),
            title: "brew doctor",
            args: ["doctor"],
            succeeded: true,
            statusSummary: "Succeeded",
            finishedAt: Date().addingTimeInterval(-3600 * 28),
            durationSeconds: 2.8
        )
    ]

    static let sampleBrewfile: String = """
    # Sample Brewfile (Taproom Demo Mode)
    tap "aungmyokyaw/tap"

    brew "git"
    brew "ripgrep"
    brew "jq"
    brew "fd"
    brew "bat"
    brew "node"
    brew "python@3.13"
    brew "postgresql@17"
    brew "redis"
    brew "nginx"

    cask "visual-studio-code"
    cask "ghostty"
    """
}
