import StashCore
import SwiftUI

/// Разделы сайдбара (как в прототипе).
enum AppSection: String, CaseIterable, Identifiable {
    case overview = "Обзор", expenses = "Расходы", income = "Доходы"
    case capital = "Капитал", events = "События", forecast = "Прогноз"
    case securities = "Бумаги", crypto = "Крипта"
    case settings = "Настройки"

    /// Разделы учёта; «Настройки» — отдельно, под чертой (как в прототипе).
    static let ledger: [AppSection] = [.overview, .expenses, .income, .capital, .events, .forecast]
    static let portfolio: [AppSection] = [.securities, .crypto]

    /// Заголовок в шапке (в сайдбаре — короткий `rawValue`).
    var title: String {
        switch self {
        case .securities: "Ценные бумаги"
        case .crypto: "Криптопортфель"
        default: rawValue
        }
    }

    var id: Self { self }
    var showsPeriod: Bool { self != .settings && self != .events && self != .forecast }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .expenses: "arrow.up.right"
        case .income: "arrow.down.left"
        case .capital: "chart.line.uptrend.xyaxis"
        case .events: "flag"
        case .forecast: "binoculars"
        case .securities: "chart.line.uptrend.xyaxis.circle"
        case .crypto: "bitcoinsign.circle"
        case .settings: "gearshape"
        }
    }
}

/// Оболочка после входа: сайдбар, период и ₽/$, ⌘K, плашка сейфа (⌘L).
struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var section = AppSection.overview
    @State private var touchIDError: String?
    @State private var entry: EntryRequest?

    var body: some View {
        Group {
            if let workspace = model.workspace {
                AppChrome(section: section, vaultName: workspace.vault.name,
                          isDemo: workspace.vault.name == DemoGenerator.vaultName,
                          select: { section = $0 }, record: { entry = EntryRequest() }, lock: { model.lock() }) {
                    if section.showsPeriod { PeriodPicker() }
                } content: {
                    detail
                        .environment(\.openEntry, OpenEntry { entry = $0 })
                        .environment(\.openSection, OpenSection { section = $0 })
                        .entryToastHost()
                }
                .environment(workspace)
                .sheet(item: $entry) { EntrySheet(request: $0).environment(workspace) }
            }
        }
        .alert("Включить Touch ID заново?", isPresented: Bindable(model).offerTouchID) {
            Button("Включить") { Task { await reenableTouchID() } }
            Button("Не сейчас", role: .cancel) {}
        } message: {
            Text("Отпечатки изменились, и прежний ключ Touch ID перестал работать.")
        }
        .alert("Touch ID", isPresented: Binding(get: { touchIDError != nil }, set: { if !$0 { touchIDError = nil } })) {
            Button("OK") {}
        } message: {
            Text(touchIDError ?? "")
        }
    }

    @ViewBuilder private var detail: some View {
        switch section {
        case .overview: OverviewScreen()
        case .expenses: FlowsScreen(kind: .expenses)
        case .income: FlowsScreen(kind: .income)
        case .capital: CapitalScreen()
        case .events: EventsScreen()
        case .forecast: ForecastScreen()
        case .securities: PortfolioScreen(group: .securities)
        case .crypto: PortfolioScreen(group: .crypto)
        case .settings: SettingsView()
        }
    }

    private func reenableTouchID() async {
        guard let vault = model.vault else { return }
        do { try await model.setTouchID(true, for: vault) } catch { touchIDError = error.localizedDescription }
    }
}

/// Перейти в раздел из экрана (например, пункт «Требует внимания» → «Капитал»).
struct OpenSection {
    let action: (AppSection) -> Void
    init(_ action: @escaping (AppSection) -> Void) { self.action = action }
    func callAsFunction(_ section: AppSection) { action(section) }
}

extension EnvironmentValues {
    @Entry var openSection = OpenSection { _ in }
}
