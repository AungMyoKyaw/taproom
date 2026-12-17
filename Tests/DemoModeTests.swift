import Foundation
import Testing
@testable import Taproom

@Suite("Demo Mode Tests")
@MainActor
struct DemoModeTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "dev.taproom.tests.demo.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @Test("DemoBrewRunner produces valid JSON for all read commands and respects --greedy")
    func demoRunnerJSONParsing() async throws {
        let runner = DemoBrewRunner()

        let info = try await runner.run(args: ["info", "--json=v2", "--installed"])
        let packages = try BrewOutputParser.parseInstalledInfo(info.stdout)
        #expect(packages.count >= 15)
        #expect(packages.contains { $0.name == "ripgrep" && $0.kind == .formula })
        #expect(packages.contains { $0.name == "ghostty" && $0.kind == .cask })

        let outNormal = try await runner.run(args: ["outdated", "--json=v2"])
        let normalItems = try BrewOutputParser.parseOutdated(outNormal.stdout)
        #expect(normalItems.contains { $0.name == "ripgrep" })
        #expect(!normalItems.contains { $0.name == "visual-studio-code" })

        let outGreedy = try await runner.run(args: ["outdated", "--json=v2", "--greedy"])
        let greedyItems = try BrewOutputParser.parseOutdated(outGreedy.stdout)
        #expect(greedyItems.contains { $0.name == "visual-studio-code" })

        let srv = try await runner.run(args: ["services", "list", "--json"])
        let services = try BrewOutputParser.parseServices(srv.stdout)
        #expect(services.count == 3)

        let tap = try await runner.run(args: ["tap-info", "--installed", "--json"])
        let taps = try BrewOutputParser.parseTaps(tap.stdout)
        #expect(taps.count == 3)

        let ver = try await runner.run(args: ["--version"])
        #expect(ver.stdout.contains("Homebrew"))
    }

    @Test("AppState loads full offline Demo Mode dataset and supports mutations")
    func demoModeEndToEnd() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let catalog = try CatalogStore(inMemory: true)
        let state = AppState(userDefaults: defaults, catalog: catalog, initialDemoMode: true)
        await state.refreshAll()
        await state.seedDemoCatalogIfNeeded()
        await state.scanLocalApplications()

        #expect(state.isDemoMode == true)
        #expect(state.lastError == nil)
        #expect(!state.installedPackages.isEmpty)
        #expect(!state.outdatedPackages.isEmpty)
        #expect(!state.services.isEmpty)
        #expect(!state.taps.isEmpty)
        #expect(state.catalogCount >= 20)
        #expect(state.discoveredApps.contains { $0.isRosetta })
        #expect(state.discoveredApps.contains { $0.isAdoptable })
        #expect(state.generateBrewfileText().contains("brew \"ripgrep\""))

        let initialOutdatedCount = state.outdatedPackages.count
        state.upgradePackage(name: "ripgrep", kind: .formula)
        for _ in 0..<80 {
            if !state.queue.isProcessing && state.queue.jobs.allSatisfy({ $0.state.isTerminal }) && !state.isRefreshing { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        await state.refreshAll()
        #expect(state.outdatedPackages.count == initialOutdatedCount - 1)
    }
}
