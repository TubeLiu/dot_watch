import Foundation
import SafariServices
import DotCore

/// Safari routes native messages only from this app's own signed extension.
/// Nothing is read from the official ChatGPT application's Keychain.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        guard let item = context.inputItems.first as? NSExtensionItem,
              let message = item.userInfo?[SFExtensionMessageKey] as? [String: Any],
              message["operation"] as? String == "connect",
              let credentials = message["credentials"] as? [String: Any],
              let token = credentials["access_token"] as? String, token.utf8.count <= 60_000,
              let account = credentials["account_id"] as? String, account.utf8.count <= 128,
              let data = try? JSONSerialization.data(withJSONObject: ["access_token": token, "account_id": account]),
              let transfer = try? PrivateCredentialTransfer(data: data, existingAccountID: nil) else {
            Self.reply(context, code: "invalid_session")
            return
        }
        let reply = ReplyContext(context)
        Task {
            var paso = "查找你的 Dot"
            do {
                // Server authentication, Dot discovery and conversation validation
                // establish actual access; locally decoded JWT claims are only a
                // routing hint. This does not start voice or alter a conversation.
                let http = DotHTTPClient(credentials: transfer.credentials)
                let dot = try await http.discover()
                paso = "验证你的 Dot 对话"
                try await http.verifyThread(dot)
                paso = "在本机保存连接信息"
                try await BrowserStagingWorker.shared.stage(transfer)
                reply.complete(code: "ready")
            } catch {
                if (error as? DotError) == .accountChangeRequiresSignOut { reply.complete(code: "sign_out_first") }
                else { reply.complete(code: "access_unavailable", detalle: Self.detalle(seguroPara: error, paso: paso)) }
            }
        }
    }

    private static func detalle(seguroPara error: any Error, paso: String) -> String {
        // Nunca devuelve descripciones de errores de red, direcciones ni contenido del servidor.
        let mensaje = "未能\(paso)。"
        switch error as? DotError {
        case .http(let codigo): return "\(mensaje) 服务返回 HTTP \(codigo)。"
        case .invalidCredentials: return "\(mensaje) 当前登录会话无法完成此操作。"
        case .invalidResponse: return "\(mensaje) 服务返回了无法识别的内容。"
        case .unavailable: return "\(mensaje) 该账号没有可用的 Dot。"
        case .identityMismatch: return "\(mensaje) 服务返回的对话与预期不符。"
        default:
            if let errorDeRed = error as? URLError {
                return "\(mensaje) 网络连接错误（\(errorDeRed.errorCode)）。"
            }
            return mensaje
        }
    }

    private static func reply(_ context: NSExtensionContext, code: String, detalle: String? = nil) {
        let item = NSExtensionItem()
        var respuesta: [String: Any] = ["ok": code == "ready", "code": code]
        respuesta["detalle"] = detalle
        item.userInfo = [SFExtensionMessageKey: respuesta]
        context.completeRequest(returningItems: [item], completionHandler: nil)
    }

    private final class ReplyContext: @unchecked Sendable {
        let context: NSExtensionContext
        init(_ context: NSExtensionContext) { self.context = context }
        func complete(code: String, detalle: String? = nil) {
            SafariWebExtensionHandler.reply(context, code: code, detalle: detalle)
        }
    }
}

private actor BrowserStagingWorker {
    static let shared = BrowserStagingWorker()
    func stage(_ transfer: PrivateCredentialTransfer) throws { try PrivateBrowserStaging.stage(transfer) }
}
