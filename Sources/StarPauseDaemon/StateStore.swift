import Foundation
import StarPauseCore

final class StateStore {
    let dataDir: URL
    let configURL: URL
    let stateURL: URL

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(dataDir: String) {
        self.dataDir = URL(fileURLWithPath: dataDir, isDirectory: true)
        self.configURL = self.dataDir.appendingPathComponent("config.json")
        self.stateURL = self.dataDir.appendingPathComponent("state.json")

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    func ensureDirectoryExists() throws {
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    }

    func loadConfig() -> RuleConfig {
        guard let data = try? Data(contentsOf: configURL),
              let config = try? decoder.decode(RuleConfig.self, from: data) else {
            return .default
        }
        return config
    }

    func saveConfig(_ config: RuleConfig) throws {
        try ensureDirectoryExists()
        let data = try encoder.encode(config)
        try atomicWrite(data, to: configURL)
    }

    func loadState(now: Date = Date()) -> DaemonState {
        if let data = try? Data(contentsOf: stateURL),
           var state = try? decoder.decode(DaemonState.self, from: data) {
            if let diskConfigData = try? Data(contentsOf: configURL),
               let diskConfig = try? decoder.decode(RuleConfig.self, from: diskConfigData) {
                state.config = diskConfig
            }
            return state
        }
        let config = loadConfig()
        return DaemonState.initial(config: config, at: now)
    }

    func saveState(_ state: DaemonState) throws {
        try ensureDirectoryExists()
        let data = try encoder.encode(state)
        try atomicWrite(data, to: stateURL)
    }

    private func atomicWrite(_ data: Data, to destination: URL) throws {
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).tmp.\(UUID().uuidString)")
        try data.write(to: tempURL, options: .atomic)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destination)
        }
    }
}
