import GRDB
import StashCore
import SwiftUI

/// «Правила раскладки» в Настройках (Ж6): список, «+ Правило», удалить. Применяет правила агент при импорте.
struct RulesSection: View {
    @Environment(Workspace.self) private var workspace
    @State private var rules: [RuleInfo] = []
    @State private var adding = false
    @State private var error: String?

    var body: some View {
        SettingsCard("Правила раскладки") {
            ForEach(rules, id: \.id) { rule in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(RulesSection.condition(rule))
                        Text("→ " + rule.category + (rule.tag.map { " · #\($0)" } ?? ""))
                            .font(.callout).foregroundStyle(Color.cobalt)
                    }
                    Spacer()
                    Text(rule.origin == "user" ? "ты" : "агент")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(rule.origin == "user" ? Color.primary.opacity(0.07) : Color.cobalt.opacity(0.12), in: Capsule())
                        .foregroundStyle(rule.origin == "user" ? Color.secondary : Color.cobalt)
                    Button { Task { await delete(rule) } } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help("Удалить правило")
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(Color.neg) }
            Button("+ Правило…") { adding = true }
            Text("Хранятся в сейфе, применяет их агент при импорте выписки. «Агент» — правило, которое он предложил, а ты принял.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task(id: workspace.revision) { await load() }
        .sheet(isPresented: $adding) { RuleEditor().environment(workspace) }
    }

    /// `мерчант содержит «Пятёрочка» · сумма 100–500`.
    static func condition(_ r: RuleInfo) -> String {
        var parts: [String] = []
        if let m = r.matchMerchant { parts.append("мерчант содержит «\(m)»") }
        if let c = r.matchBankCategory { parts.append("категория банка «\(c)»") }
        if let t = r.matchText { parts.append("текст содержит «\(t)»") }
        switch (r.matchAmountMin, r.matchAmountMax) {
        case let (min?, max?): parts.append("сумма \(min)–\(max)")
        case let (min?, nil): parts.append("сумма от \(min)")
        case let (nil, max?): parts.append("сумма до \(max)")
        case (nil, nil): break
        }
        if let kind = r.kind { parts.append(RuleEditor.Kind(rawValue: kind)?.title ?? kind) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        do { rules = try await workspace.read { try Dictionaries.rules($0) } } catch { self.error = error.localizedDescription }
    }

    private func delete(_ rule: RuleInfo) async {
        do {
            let id = rule.id
            try await workspace.write { try Dictionaries.deleteRule($0, id: id) }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

/// Новое правило: условия (хотя бы одно) → категория, при желании событие.
private struct RuleEditor: View {
    enum Kind: String, CaseIterable, Identifiable {
        case expense, income, refund
        var id: Self { self }
        var title: String {
            switch self { case .expense: "трата"; case .income: "доход"; case .refund: "возврат" }
        }
        var categoryKind: String { self == .income ? "income" : "expense" }
    }

    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var merchant = ""
    @State private var bankCategory = ""
    @State private var text = ""
    @State private var amountMin = ""
    @State private var amountMax = ""
    @State private var kind = Kind.expense
    @State private var category = ""
    @State private var tag = ""
    @State private var categories: [CategoryInfo] = []
    @State private var tags: [TagInfo] = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Новое правило").font(.title2.bold())
            Form {
                Section("Если") {
                    TextField("Мерчант содержит", text: $merchant)
                    TextField("Категория банка", text: $bankCategory)
                    TextField("Текст содержит", text: $text)
                    HStack {
                        TextField("Сумма от", text: $amountMin)
                        TextField("до", text: $amountMax)
                    }
                    Picker("Вид", selection: $kind) {
                        ForEach(Kind.allCases) { Text($0.title).tag($0) }
                    }
                }
                Section("То") {
                    Picker("Категория", selection: $category) {
                        Text("—").tag("")
                        ForEach(categories.filter { $0.kind == kind.categoryKind }, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    Picker("Событие", selection: $tag) {
                        Text("— нет").tag("")
                        ForEach(tags, id: \.name) { Text($0.name).tag($0.name) }
                    }
                }
            }
            .formStyle(.grouped)
            if let error { Text(error).foregroundStyle(Color.neg) }
            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { dismiss() }
                Button("Добавить") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(category.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 460)
        .onChange(of: kind) { category = "" }
        .task {
            do {
                (categories, tags) = try await workspace.read { (try Dictionaries.categories($0), try Dictionaries.tags($0)) }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func save() async {
        let value = { (s: String) -> String? in
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        let amount = { (s: String) in value(s)?.replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: " ", with: "") }
        let (merchant, bank, text, min, max) = (value(merchant), value(bankCategory), value(text), amount(amountMin), amount(amountMax))
        let (category, kind, tag) = (category, kind.rawValue, value(tag))
        do {
            _ = try await workspace.write {
                try Dictionaries.addRule($0, category: category, kind: kind, matchMerchant: merchant, matchBankCategory: bank,
                                         matchText: text, amountMin: min, amountMax: max, tag: tag, origin: "user")
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
