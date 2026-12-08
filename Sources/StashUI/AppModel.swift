import Foundation
import Observation
import StashCore
import Synchronization

/// Состояние приложения: сейфы, открытый сейф, настройки (UserDefaults — нужны до открытия сейфа).
@MainActor @Observable
final class AppModel {
    let store: VaultStore
    private(set) var vaults: [VaultInfo] = []
    private(set) var vault: Vault? {
        didSet {
            agentVault.set(vault)
            guard vault !== oldValue else { return }
            workspace?.stop()
            workspace = vault.map(Workspace.init)
            workspace?.observe()
            workspace?.startDaily()
        }
    }
    /// Период, валюта и обновление экранов открытого сейфа.
    private(set) var workspace: Workspace?
    var selected: String?
    private(set) var isBusy = false
    /// Ошибка входа — показывается на экране входа.
    private(set) var lockError: String?
    /// Ошибка создания демо при запуске.
    private(set) var setupError: String?
    /// После входа паролем предложить заново включить Touch ID (он сбился).
    var offerTouchID = false
    /// Когда экран входа сам спросит Touch ID (macOS не умеет ждать палец без системного окна).
    enum TouchIDPrompt { case none, launch, onReturn, onActivity }
    @ObservationIgnored private var touchIDPrompt = TouchIDPrompt.launch

    var autolockMinutes: Int { didSet { defaults.set(autolockMinutes, forKey: "autolockMinutes") } }
    var lockOnSleep: Bool { didSet { defaults.set(lockOnSleep, forKey: "lockOnSleep") } }
    private var lastVault: String? { didSet { defaults.set(lastVault, forKey: "lastVault") } }

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var locker: Locker?
    /// Сокет агента: отвечает от имени открытого сейфа, заблокировано — `locked`.
    @ObservationIgnored private var agentServer: AgentServer?
    @ObservationIgnored private let agentVault = SharedVault()
    @ObservationIgnored private var touchIDFailed = false

    init() {
        if let root = ProcessInfo.processInfo.environment["STASH_ROOT"] {
            store = VaultStore(root: URL(filePath: root, directoryHint: .isDirectory))
        } else {
            store = VaultStore()
        }
        autolockMinutes = defaults.object(forKey: "autolockMinutes") as? Int ?? 5
        lockOnSleep = defaults.object(forKey: "lockOnSleep") as? Bool ?? true
        lastVault = defaults.string(forKey: "lastVault")
    }

    var selectedInfo: VaultInfo? { vaults.first { $0.name == selected } }
    var currentInfo: VaultInfo? { vaults.first { $0.name == vault?.name } }

    // MARK: запуск

    func start() async {
        guard locker == nil else { return }
        locker = Locker(model: self)
        UpdateChecker.shared.start()
        refreshVaults()
        let agentVault = agentVault
        do {
            agentServer = try AgentServer(path: store.root.appending(path: "agent.sock").path) { request in
                AgentAPI.handle(request, vault: agentVault.get(), fetch: HTTP.live)
            }
        } catch {
            setupError = "Сокет агента: \(error.localizedDescription)"
        }
        if !store.exists(DemoGenerator.vaultName) {
            do { try await recreateDemo() } catch { setupError = error.localizedDescription }
        }
        selected = vaults.first { $0.name == lastVault }?.name ?? vaults.first?.name
    }

    func refreshVaults() {
        do { vaults = try store.list() } catch { setupError = error.localizedDescription }
    }

    func select(_ name: String) {
        selected = name
        lockError = nil
    }

    // MARK: вход

    func openUnprotected() async {
        guard let name = selected else { return }
        let store = store
        _ = await unlock(viaPassword: false) { try store.openUnprotected(name: name) }
    }

    @discardableResult
    func open(password: String) async -> Bool {
        guard let name = selected else { return false }
        let store = store
        return await unlock(viaPassword: true) { try store.open(name: name, password: password) }
    }

    @discardableResult
    func openWithTouchID() async -> Bool {
        guard let name = selected else { return false }
        let store = store
        return await unlock(viaPassword: false) {
            try store.openWithTouchID(name: name, reason: "Открыть сейф «\(name)»")
        }
    }

    /// «Забыл пароль»: ключ восстановления открывает сейф, затем задаём новый пароль.
    @discardableResult
    func recover(key text: String, newPassword: String) async -> Bool {
        guard let name = selected else { return false }
        guard let key = RecoveryKey(parsing: text) else {
            lockError = VaultError.wrongRecoveryKey.localizedDescription
            return false
        }
        let store = store
        return await unlock(viaPassword: true) {
            let vault = try store.open(name: name, recoveryKey: key)
            try vault.changePassword(to: newPassword)
            return vault
        }
    }

    private func unlock(viaPassword: Bool, _ work: @escaping @Sendable () throws -> Vault) async -> Bool {
        isBusy = true
        lockError = nil
        defer { isBusy = false }
        do {
            let opened = try await background(work)
            vault = opened
            lastVault = opened.name
            offerTouchID = viaPassword && touchIDFailed
            touchIDFailed = false
            locker?.touch()
            return true
        } catch VaultError.cancelled {
            return false
        } catch {
            if case VaultError.touchIDFailed = error { touchIDFailed = true }
            lockError = error.localizedDescription
            return false
        }
    }

    // MARK: блокировка

    /// `auto` — по бездействию, сну, блокировке экрана: Touch ID спросим при первом действии в окне.
    /// Вручную (⌘L) — только когда вернутся в приложение из другого.
    func lock(auto: Bool = false) {
        guard let opened = vault else { return }
        touchIDPrompt = auto ? .onActivity : .onReturn
        vault = nil
        do { try opened.close() } catch { lockError = error.localizedDescription }
        selected = opened.name
        refreshVaults()
    }

    /// Событие для автозапроса Touch ID: запуск, возврат в приложение, действие в окне.
    func touchIDTrigger(_ event: TouchIDPrompt) {
        let due = switch (touchIDPrompt, event) {
        case (.launch, .launch), (.onReturn, .onReturn), (.onActivity, .onReturn), (.onActivity, .onActivity): true
        default: false
        }
        guard due, vault == nil, !isBusy,
              let info = selectedInfo, info.protection == .password, info.touchIDEnabled else { return }
        touchIDPrompt = .none
        Task { await openWithTouchID() }
    }

    // MARK: сейфы

    /// Создаёт сейф, но не делает его текущим: сначала пользователь сохраняет ключ (`finishCreate`).
    func createVault(name: String, password: String) async throws -> (Vault, RecoveryKey) {
        let store = store
        let (vault, key) = try await background { try store.create(name: name, password: password) }
        guard let key else { preconditionFailure("сейф с паролем всегда выдаёт ключ восстановления") }
        return (vault, key)
    }

    func finishCreate(_ created: Vault) {
        refreshVaults()
        vault = created
        selected = created.name
        lastVault = created.name
        locker?.touch()
    }

    func changePassword(to password: String) async throws {
        guard let vault else { return }
        try await background { try vault.changePassword(to: password) }
    }

    func regenerateRecoveryKey() async throws -> RecoveryKey? {
        guard let vault else { return nil }
        return try await background { try vault.regenerateRecoveryKey() }
    }

    func setTouchID(_ on: Bool, for vault: Vault) async throws {
        defer { refreshVaults() }
        try await background { on ? try vault.enableTouchID() : try vault.disableTouchID() }
    }

    func recreateDemo() async throws {
        let store = store
        let today = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        defer { refreshVaults() }
        try await background {
            try DemoGenerator.recreate(in: store, today: today).close()
        }
    }
}

/// Тяжёлое (PBKDF2, запрос отпечатка) — не на main.
private func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(operation: work).value
}

/// Открытый сейф для очереди сокета: модель живёт на главном потоке, запросы агента — на фоновой.
final class SharedVault: Sendable {
    private let current = Mutex<Vault?>(nil)
    func get() -> Vault? { current.withLock { $0 } }
    func set(_ vault: Vault?) { current.withLock { $0 = vault } }
}
