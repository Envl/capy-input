import AppKit
import Carbon

@MainActor
final class CapyModelsService: NSObject, ObservableObject {
    static let shared = CapyModelsService()

    private static let contextRerankingKey = "capyModelsContextReranking"
    private static let typoRecoveryKey = "capyModelsTypoRecovery"

    private let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/CapyModels", isDirectory: true)
    private var enabledURL: URL { cacheDirectory.appendingPathComponent("enabled") }
    private var socketURL: URL { cacheDirectory.appendingPathComponent("ipc.sock") }

    @Published private(set) var contextRerankingEnabled = UserDefaults.standard.bool(forKey: contextRerankingKey)
    @Published private(set) var typoRecoveryEnabled = UserDefaults.standard.bool(forKey: typoRecoveryKey)
    @Published var error: String?

    private var server: CapyModelsServer?
    private var configureTask: Task<Void, Never>?

    var isAnyEnabled: Bool {
        contextRerankingEnabled || typoRecoveryEnabled
    }

    private override init() {
        super.init()
    }

    func start() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(inputSourceChanged),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil
        )
        if isAnyEnabled {
            do {
                try arm()
            } catch {
                fail(error)
            }
        }
    }

    func setContextRerankingEnabled(_ enabled: Bool) {
        updateFlags(context: enabled, recovery: typoRecoveryEnabled)
    }

    func setTypoRecoveryEnabled(_ enabled: Bool) {
        updateFlags(context: contextRerankingEnabled, recovery: enabled)
    }

    func disarm() {
        configureTask?.cancel()
        configureTask = nil
        try? FileManager.default.removeItem(at: enabledURL)
        server?.stop()
        server = nil
        Task.detached {
            await CapyModelsEngine.shared.evictAll()
        }
    }

    private func updateFlags(context: Bool, recovery: Bool) {
        let previousContext = contextRerankingEnabled
        let previousRecovery = typoRecoveryEnabled
        contextRerankingEnabled = context
        typoRecoveryEnabled = recovery

        if context || recovery {
            do {
                try arm()
                UserDefaults.standard.set(context, forKey: Self.contextRerankingKey)
                UserDefaults.standard.set(recovery, forKey: Self.typoRecoveryKey)
            } catch {
                contextRerankingEnabled = previousContext
                typoRecoveryEnabled = previousRecovery
                if !isAnyEnabled { disarm() }
                self.error = error.localizedDescription
            }
        } else {
            disarm()
            UserDefaults.standard.set(false, forKey: Self.contextRerankingKey)
            UserDefaults.standard.set(false, forKey: Self.typoRecoveryKey)
        }
    }

    private func arm() throws {
        let needsStart = (server == nil)
        var redeploy = false
        if needsStart {
            redeploy = try CapyModelsSetup.install()
            let newServer = CapyModelsServer(socketURL: socketURL)
            try newServer.start()
            server = newServer
        }

        try writeEnabledMarker(context: contextRerankingEnabled, recovery: typoRecoveryEnabled)
        scheduleConfigure(context: contextRerankingEnabled, recovery: typoRecoveryEnabled)

        if redeploy {
            SquirrelMaintenance.reload(automatic: true)
        }
    }

    private func writeEnabledMarker(context: Bool, recovery: Bool) throws {
        try FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let payload = "\(context ? 1 : 0)\t\(recovery ? 1 : 0)\n"
        try Data(payload.utf8).write(to: enabledURL, options: .atomic)
    }

    private func scheduleConfigure(context: Bool, recovery: Bool) {
        configureTask?.cancel()
        configureTask = Task.detached(priority: .userInitiated) {
            await CapyModelsEngine.shared.configure(
                contextReranking: context,
                typoRecovery: recovery
            )
        }
    }

    private func fail(_ error: Error) {
        contextRerankingEnabled = false
        typoRecoveryEnabled = false
        UserDefaults.standard.set(false, forKey: Self.contextRerankingKey)
        UserDefaults.standard.set(false, forKey: Self.typoRecoveryKey)
        disarm()
        self.error = error.localizedDescription
    }

    @objc private func inputSourceChanged() {
        guard isAnyEnabled, SquirrelMaintenance.isSelected != true else { return }
        SquirrelMaintenance.flush(automatic: true)
    }
}
