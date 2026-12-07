import AppKit
import KirkTranslation
import HotkeyDiagnostics
import Security
import SwiftUI

enum AIProvider: String, CaseIterable {
    case chatGPT, antigravity, apiKey

    var title: String {
        switch self {
        case .chatGPT: return "ChatGPT"
        case .antigravity: return "本机 agy"
        case .apiKey: return "自带 API 密钥"
        }
    }
}

@MainActor final class AITranslationSettings: ObservableObject {
    static let shared = AITranslationSettings()
    private static let service = (Bundle.main.bundleIdentifier ?? "dev.hotkey.translation-plugin") + ".translation"

    let plan = ChatGPTPlan(
        service: AITranslationSettings.service,
        applicationName: Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true ? "Hotkey Dev" : "Hotkey",
        hostPreferenceKey: AITranslationSettings.service + ".chatgpt.host"
    )
    @Published var provider = AIProvider(rawValue: UserDefaults.standard.string(forKey: "ai.provider") ?? "") ?? .chatGPT {
        didSet { UserDefaults.standard.set(provider.rawValue, forKey: "ai.provider") }
    }
    @Published private(set) var baseURL = UserDefaults.standard.string(forKey: "ai.baseURL") ?? ""
    @Published private(set) var model = UserDefaults.standard.string(forKey: "ai.model") ?? ""
    @Published private(set) var agyPath = UserDefaults.standard.string(forKey: "ai.agyPath") ?? ""
    @Published var agyModel = UserDefaults.standard.string(forKey: "ai.agyModel") ?? "" {
        didSet { UserDefaults.standard.set(agyModel, forKey: "ai.agyModel") }
    }
    @Published private(set) var isSignedIn = false

    private init() { isSignedIn = plan.isSignedIn }

    var resolvedAgyExecutable: URL? {
        AntigravityCLI.resolveExecutable(explicitPath: agyPath)
    }

    var hasColdStartNotice: Bool {
        provider == .antigravity
    }

    var destination: String? {
        switch provider {
        case .chatGPT: return isSignedIn ? "ChatGPT（\(ChatGPTPlan.defaultTranslationModel)）" : nil
        case .antigravity:
            guard resolvedAgyExecutable != nil else { return nil }
            let label = agyModel.isEmpty ? "自动" : agyModel
            return "本机 agy（\(label)）"
        case .apiKey:
            guard let config = try? CloudTranslation(baseURL: baseURL, model: model) else { return nil }
            return config.endpoint.absoluteString
        }
    }

    func translate(
        _ text: String,
        segmentMarker: String?,
        onReady: (() -> Void)? = nil,
        onText: ((String) -> Void)? = nil
    ) async throws -> String {
        switch provider {
        case .chatGPT:
            return try await plan.translate(
                text, target: "Simplified Chinese", model: ChatGPTPlan.defaultTranslationModel,
                segmentMarker: segmentMarker, onSessionReady: onReady, onText: onText
            )
        case .antigravity:
            let cli = try AntigravityCLI(executablePath: agyPath)
            return try await cli.translate(
                text, target: "Simplified Chinese", model: agyModel,
                segmentMarker: segmentMarker, onReady: onReady, onText: onText
            )
        case .apiKey:
            let config = try CloudTranslation(baseURL: baseURL, model: model)
            guard let key = apiKey(for: config.endpoint) else { throw SettingsError.missingKey }
            try Task.checkCancellation()
            return try await config.translate(text, target: "Simplified Chinese", apiKey: key, segmentMarker: segmentMarker)
        }
    }

    func saveAgyPath(_ path: String) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || AntigravityCLI.resolveExecutable(explicitPath: trimmed) != nil else {
            throw AntigravityCLI.Failure.executableNotFound
        }
        agyPath = trimmed
        UserDefaults.standard.set(trimmed, forKey: "ai.agyPath")
    }

    func loadAgyModels(explicitPath: String) async throws -> [AntigravityCLI.Model] {
        let cli = try AntigravityCLI(executablePath: explicitPath)
        return try await cli.models()
    }

    func signIn() async throws {
        defer { isSignedIn = plan.isSignedIn }
        let operation = HotkeyDiagnostics.shared.begin("translation", "authorization")
        do {
            try await plan.signIn { NSWorkspace.shared.open($0) }
            operation.finish()
        } catch {
            operation.finish(level: Task.isCancelled ? .info : .error,
                             errorCode: Task.isCancelled ? "cancelled" : "authorization_failed")
            throw error
        }
    }

    func signOut() async throws {
        defer { isSignedIn = plan.isSignedIn }
        try await plan.signOut()
    }

    func save(baseURL: String, model: String, key: String) throws {
        let config = try CloudTranslation(baseURL: baseURL, model: model)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            guard apiKey(for: config.endpoint) != nil else { throw SettingsError.missingKey }
        } else {
            guard !key.contains(where: \.isWhitespace) else { throw SettingsError.invalidKey }
            let query = keychainQuery(config.endpoint)
            let value = [kSecValueData as String: Data(key.utf8)]
            var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = config.model
        UserDefaults.standard.set(self.baseURL, forKey: "ai.baseURL")
        UserDefaults.standard.set(self.model, forKey: "ai.model")
    }

    private func keychainQuery(_ endpoint: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: endpoint.absoluteString]
    }

    private func apiKey(for endpoint: URL) -> String? {
        var query = keychainQuery(endpoint)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private enum SettingsError: LocalizedError {
        case missingKey, invalidKey
        var errorDescription: String? {
            switch self {
            case .missingKey: return "请在 AI 翻译设置中填写 API 密钥。"
            case .invalidKey: return "API 密钥不能含空白字符。"
            }
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case ChatGPTPlan.Failure.signInRequired: return "请在 AI 翻译设置中登录 ChatGPT。"
        case ChatGPTPlan.Failure.signInTimedOut: return "授权超时，请重试。"
        case ChatGPTPlan.Failure.usageLimit: return "已达 ChatGPT 用量上限。"
        case ChatGPTPlan.Failure.accessDenied: return "ChatGPT 未授权此请求，请检查套餐和授权。"
        case ChatGPTPlan.Failure.invalidAuthorization: return "ChatGPT 未返回有效授权，请重新登录。"
        case let failure as ChatGPTPlan.HTTPFailure:
            return "ChatGPT 请求失败（HTTP \(failure.status)）。" + message(for: failure.reason)
        case let failure as ChatGPTPlan.Failure:
            return "ChatGPT 操作失败（\(failure.rawValue)）。"
        case AntigravityCLI.Failure.executableNotFound: return "未找到本机 agy CLI，请先安装或在设置中填写路径。"
        case AntigravityCLI.Failure.launchFailed(let detail): return detail.isEmpty ? "无法启动本机 agy CLI。" : detail
        case AntigravityCLI.Failure.signInRequired: return "本机 agy CLI 尚未登录，请先在终端运行 agy 完成登录。"
        case AntigravityCLI.Failure.usageLimit: return "已达 Antigravity / Gemini 订阅用量上限。"
        case AntigravityCLI.Failure.timedOut: return "本机 agy CLI 响应超时，请稍后重试。"
        case AntigravityCLI.Failure.invalidResponse: return "本机 agy CLI 未返回可用的译文。"
        case AntigravityCLI.Failure.executionFailed(let code, let detail):
            return detail.isEmpty ? "本机 agy CLI 执行失败（退出码 \(code)）。" : detail
        case CloudTranslation.Failure.invalidConfiguration: return "请填写有效的 HTTPS API 基础地址和模型名。"
        case CloudTranslation.Failure.inputTooLong: return "原文太长，请缩短后再翻译。"
        case CloudTranslation.Failure.invalidResponse: return "服务未返回可用的译文。"
        default: return error.localizedDescription
        }
    }
}

@MainActor final class AISetupModel: ObservableObject {
    enum Action { case signIn, signOut, loadAgyModels }

    @Published var baseURL: String
    @Published var model: String
    @Published var agyPath: String
    @Published var agyModels: [AntigravityCLI.Model] = []
    @Published var key = ""
    @Published var error = ""
    @Published var action: Action?

    init(settings: AITranslationSettings) {
        baseURL = settings.baseURL
        model = settings.model
        agyPath = settings.agyPath
    }
}

struct AITranslationSetupView: View {
    @ObservedObject var settings: AITranslationSettings
    @StateObject private var form: AISetupModel
    let close: () -> Void

    @MainActor init(settings: AITranslationSettings, close: @escaping () -> Void) {
        self.settings = settings
        self.close = close
        _form = StateObject(wrappedValue: AISetupModel(settings: settings))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("AI 翻译设置", systemImage: "sparkles").font(.headline)
            Picker("服务", selection: $settings.provider) {
                ForEach(AIProvider.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(form.action != nil)
            .onChange(of: settings.provider) { _, _ in form.error = ""; form.key = "" }

            switch settings.provider {
            case .chatGPT:
                Text("登录并授权使用自己的 ChatGPT 套餐额度。")
                    .foregroundStyle(.secondary)
                if let action = form.action {
                    ProgressView(action == .signIn ? "请在浏览器中完成授权…" : "正在退出…").controlSize(.small)
                } else if settings.isSignedIn {
                    Text(settings.plan.email ?? "已登录")
                    Button("退出 ChatGPT") { form.action = .signOut }
                } else {
                    Button("登录 ChatGPT") { form.action = .signIn }
                }
            case .antigravity:
                let resolved = AntigravityCLI.resolveExecutable(explicitPath: form.agyPath)
                Text("通过本机 Antigravity CLI (agy) 复用已登录的 Gemini 订阅额度。")
                    .foregroundStyle(.secondary)
                Text("提示：每次调用 agy CLI 需要冷启动语言服务，单次耗时通常约 15–20 秒；如需秒级响应，可改用「自带 API 密钥」直连 Gemini API。")
                    .font(.callout)
                    .foregroundStyle(.orange)
                if let resolved {
                    LabeledContent("已检测到 agy", value: resolved.path).font(.callout)
                } else {
                    Text("未找到本机 agy CLI，请先安装或填写完整路径。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    TextField("agy 路径", text: $form.agyPath, prompt: Text("留空自动查找"))
                    Button("保存") {
                        form.error = ""
                        do {
                            try settings.saveAgyPath(form.agyPath)
                            form.agyPath = settings.agyPath
                        } catch {
                            form.error = AITranslationSettings.message(for: error)
                        }
                    }
                }
                if form.action == .loadAgyModels {
                    ProgressView("正在获取 agy 可用模型…").controlSize(.small)
                } else {
                    if !form.agyModels.isEmpty {
                        Picker("模型", selection: $settings.agyModel) {
                            Text("自动（低思考强度）").tag("")
                            ForEach(form.agyModels) { Text($0.displayName).tag($0.slug) }
                        }
                    } else {
                        LabeledContent("模型", value: settings.agyModel.isEmpty ? "自动（低思考强度）" : settings.agyModel)
                    }
                    HStack {
                        if !settings.agyModel.isEmpty {
                            Button("恢复自动模型") { settings.agyModel = "" }
                        }
                        Button("获取模型列表") { form.action = .loadAgyModels }
                            .disabled(resolved == nil)
                    }
                }
            case .apiKey:
                TextField("API 基础地址", text: $form.baseURL, prompt: Text("https://api.openai.com/v1"))
                TextField("模型名", text: $form.model)
                SecureField("API 密钥", text: $form.key, prompt: Text("留空则保留已保存密钥"))
                Button("保存") {
                    do {
                        try settings.save(baseURL: form.baseURL, model: form.model, key: form.key)
                        close()
                    } catch {
                        form.error = AITranslationSettings.message(for: error)
                    }
                }
            }

            if !form.error.isEmpty { Text(form.error).foregroundStyle(.secondary).textSelection(.enabled) }
            Spacer()
            Button(form.action == .signIn ? "取消授权" : "返回翻译", action: close)
                .keyboardShortcut(.cancelAction)
                .disabled(form.action == .signOut)
        }
        .padding(18)
        .task(id: form.action) {
            guard let action = form.action else { return }
            form.error = ""
            do {
                switch action {
                case .signIn: try await settings.signIn()
                case .signOut: try await settings.signOut()
                case .loadAgyModels:
                    let available = try await settings.loadAgyModels(explicitPath: form.agyPath)
                    try Task.checkCancellation()
                    form.agyModels = available
                    if !settings.agyModel.isEmpty && !available.contains(where: { $0.slug == settings.agyModel }) {
                        settings.agyModel = ""
                    }
                    if available.isEmpty { form.error = "未获取到可用模型。" }
                }
            } catch {
                if !Task.isCancelled { form.error = AITranslationSettings.message(for: error) }
            }
            if !Task.isCancelled { form.action = nil }
        }
    }
}
