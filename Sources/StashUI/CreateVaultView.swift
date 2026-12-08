import AppKit
import StashCore
import SwiftUI

/// Пароль дважды, минимум 8 символов.
struct NewPasswordFields: View {
    static let minLength = 8
    static func isValid(_ password: String, _ repeated: String) -> Bool {
        password.count >= minLength && password == repeated
    }

    @Binding var password: String
    @Binding var repeated: String

    var body: some View {
        SecureField("Пароль (от \(Self.minLength) символов)", text: $password)
        SecureField("Повторите пароль", text: $repeated)
        if !password.isEmpty && password.count < Self.minLength {
            Text("Минимум \(Self.minLength) символов").font(.callout).foregroundStyle(.secondary)
        } else if !repeated.isEmpty && password != repeated {
            Text("Пароли не совпадают").font(.callout).foregroundStyle(.red)
        }
    }
}

/// Ключ восстановления: показывается один раз, дальше — только с галкой «сохранил».
struct RecoveryKeyView: View {
    let key: RecoveryKey
    @Binding var saved: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ключ восстановления").font(.headline)
            Text("Показан один раз. Без пароля и без этого ключа данные не восстановить.")
                .foregroundStyle(.secondary)
            Text(key.display)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: .rect(cornerRadius: 10))
            Button("Скопировать") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(key.display, forType: .string)
            }
            Toggle("Я сохранил ключ", isOn: $saved)
        }
    }
}

/// Создание сейфа: имя → пароль → ключ восстановления → Touch ID.
struct CreateVaultView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum Step { case name, password, key, touchID }

    @State private var step = Step.name
    @State private var name = ""
    @State private var password = ""
    @State private var repeated = ""
    @State private var created: Vault?
    @State private var key: RecoveryKey?
    @State private var saved = false
    @State private var isBusy = false
    @State private var error: String?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameTaken: Bool { model.vaults.contains { $0.name == trimmedName } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Новый сейф").font(.title2.bold())
            switch step {
            case .name:
                TextField("Имя сейфа", text: $name).onSubmit(next)
                if nameTaken { Text("Сейф с таким именем уже есть").foregroundStyle(.red) }
            case .password:
                NewPasswordFields(password: $password, repeated: $repeated)
            case .key:
                if let key { RecoveryKeyView(key: key, saved: $saved) }
            case .touchID:
                Text("Открывать по Touch ID").font(.headline)
                Text("Ключ сейфа будет храниться в Secure Enclave и выдаваться только по отпечатку.")
                    .foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if isBusy { ProgressView().controlSize(.small) }
                Spacer()
                if created == nil { Button("Отмена", role: .cancel) { dismiss() } }
                if step == .touchID { Button("Пропустить", action: finish) }
                Button(step == .touchID ? "Включить" : "Далее", action: next)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canProceed || isBusy)
            }
        }
        .padding(24)
        .frame(width: 440)
        .interactiveDismissDisabled(created != nil || isBusy)
    }

    private var canProceed: Bool {
        switch step {
        case .name: !trimmedName.isEmpty && !nameTaken
        case .password: NewPasswordFields.isValid(password, repeated)
        case .key: saved
        case .touchID: true
        }
    }

    private func next() {
        guard canProceed, !isBusy else { return }
        error = nil
        switch step {
        case .name:
            step = .password
        case .password:
            Task { await create() }
        case .key:
            if Vault.isTouchIDAvailable { step = .touchID } else { finish() }
        case .touchID:
            Task { await enableTouchID() }
        }
    }

    private func create() async {
        isBusy = true
        defer { isBusy = false }
        do {
            let result = try await model.createVault(name: trimmedName, password: password)
            created = result.0
            key = result.1
            step = .key
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func enableTouchID() async {
        guard let created else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await model.setTouchID(true, for: created)
            finish()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func finish() {
        guard let created else { return }
        model.finishCreate(created)
    }
}
