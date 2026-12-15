import Foundation

/// Safe for diagnostics: never embeds server bodies, URLs, identifiers or credentials.
public enum DotError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidCredentials, invalidResponse, unavailable, identityMismatch, unsafeURL
    case http(Int), rpc(Int), timeout, disconnected, unsupportedRequest, invalidAudio
    case snapshotMismatch, fileExists
    case callAlreadyActive, callNotActive
    case accountChangeRequiresSignOut

    public var description: String {
        switch self {
        case .invalidCredentials: "ChatGPT 登录信息缺失或已失效。"
        case .invalidResponse: "无法识别服务返回的内容。"
        case .unavailable: "你的主要 Dot 暂时不可用。"
        case .identityMismatch: "无法验证 Dot 和对话是否匹配。"
        case .unsafeURL: "请求未通过服务地址安全检查。"
        case .http(let status): "服务返回 HTTP \(status)。"
        case .rpc(let code): "服务返回 RPC 错误 \(code)。"
        case .timeout: "操作超时。"
        case .disconnected: "连接已结束。"
        case .unsupportedRequest: "此操作需要使用官方 ChatGPT 应用。"
        case .invalidAudio: "音频必须为 24 kHz 的单声道 PCM16 WAV 文件。"
        case .snapshotMismatch: "下载的头像未通过完整性校验。"
        case .fileExists: "文件已存在，请选择其他保存位置。"
        case .callAlreadyActive: "语音正在连接或已接通。"
        case .callNotActive: "此语音连接已结束。"
        case .accountChangeRequiresSignOut: "连接其他账号前，请先退出登录。"
        }
    }
}

public struct ChatGPTCredentials: Sendable {
    public let accessToken: String
    public let accountID: String

    public init(accessToken: String, accountID: String) throws {
        guard !accessToken.isEmpty, !accountID.isEmpty,
              !accessToken.contains(where: \.isWhitespace),
              !accountID.contains(where: { $0.isNewline || $0 == "\r" }) else { throw DotError.invalidCredentials }
        self.accessToken = accessToken
        self.accountID = accountID
    }
}
