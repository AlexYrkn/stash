import StashCore
import SwiftUI

/// Экран входа: выбор сейфа, пароль, Touch ID, «Забыл пароль», «+ Новый сейф».
struct LockView: View {
    @Environment(AppModel.self) private var model

    @State private var password = ""
    @State private var isRecovering = false
    @State private var recoveryKey = ""
    @State private var newPassword = ""
    @State private var repeated = ""
    @State private var shakes = 0
    @State private var showCreate = false

    var body: some View {
        VStack(spacing: 20) {
            StashBrand(markSize: 68, stacked: true)
                .foregroundStyle(Color.ink)
            Text("Выбери сейф. Каждый сейф — отдельный зашифрованный файл.")
                .font(.callout)
                .foregroundStyle(Color.inkSecondary)
                .multilineTextAlignment(.center)
            if let message = model.setupError {
                Text("Не удалось создать демо: \(message)")
                    .foregroundStyle(.red)
                    .padding(10)
                    .background(.red.opacity(0.1), in: .rect(cornerRadius: 10))
            }
            VStack(spacing: 8) {
                ForEach(model.vaults) { info in
                    Button { choose(info) } label: {
                        HStack(spacing: 12) {
                            let color = info.protection == .none ? Color.warn : Color.cobalt
                            Image(systemName: info.protection == .none ? "flask" : "lock")
                                .foregroundStyle(color)
                                .frame(width: 38, height: 38)
                                .background(color.opacity(0.13), in: .rect(cornerRadius: 11))
                            Text(info.name).font(StashTypography.text(14, weight: 700))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color.surface, in: .rect(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16)
                            .strokeBorder(info.name == model.selected ? Color.cobalt : Color.hair))
                        .contentShape(.rect(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(info.name == model.selected ? .isSelected : [])
                }
                Button("+ Новый сейф") { showCreate = true }.buttonStyle(.borderless)
            }
            if let info = model.selectedInfo {
                if info.protection == .none {
                    Text("Открывается без пароля").foregroundStyle(.secondary)
                } else if isRecovering {
                    recoveryForm
                } else {
                    passwordForm(info)
                }
            }
            if model.isBusy { ProgressView().controlSize(.small) }
            if let error = model.lockError { Text(error).foregroundStyle(.red) }
        }
        .frame(width: 350)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.canvas)
        .keyframeAnimator(initialValue: 0.0, trigger: shakes) { content, x in
            content.offset(x: x)
        } keyframes: { _ in
            KeyframeTrack {
                LinearKeyframe(10, duration: 0.06)
                LinearKeyframe(-10, duration: 0.08)
                LinearKeyframe(6, duration: 0.07)
                LinearKeyframe(0, duration: 0.06)
            }
        }
        .disabled(model.isBusy)
        .sheet(isPresented: $showCreate) { CreateVaultView() }
        .task { model.touchIDTrigger(.launch) }
    }

    private func passwordForm(_ info: VaultInfo) -> some View {
        VStack(spacing: 10) {
            HStack {
                SecureField("Пароль", text: $password).onSubmit { Task { await submitPassword() } }
                if info.touchIDEnabled {
                    Button { Task { await model.openWithTouchID() } } label: { Image(systemName: "touchid") }
                        .help("Открыть по Touch ID")
                }
            }
            Button("Открыть") { Task { await submitPassword() } }
                .buttonStyle(.borderedProminent)
                .disabled(password.isEmpty)
            Button("Забыл пароль") { isRecovering = true }.buttonStyle(.borderless)
        }
    }

    private var recoveryForm: some View {
        VStack(spacing: 10) {
            TextField("Ключ восстановления", text: $recoveryKey)
                .font(.system(.body, design: .monospaced))
            NewPasswordFields(password: $newPassword, repeated: $repeated)
            Button("Задать новый пароль и открыть") {
                Task {
                    if !(await model.recover(key: recoveryKey, newPassword: newPassword)) { shakes += 1 }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(recoveryKey.isEmpty || !NewPasswordFields.isValid(newPassword, repeated))
            Button("Назад") { isRecovering = false }.buttonStyle(.borderless)
        }
    }

    private func choose(_ info: VaultInfo) {
        model.select(info.name)
        password = ""
        isRecovering = false
        if info.protection == .none { Task { await model.openUnprotected() } }
    }

    private func submitPassword() async {
        guard !password.isEmpty else { return }
        if !(await model.open(password: password)) { shakes += 1 }
    }
}
