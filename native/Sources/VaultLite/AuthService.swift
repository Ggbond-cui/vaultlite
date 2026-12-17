import Foundation
import LocalAuthentication

// MARK: - 结果与错误

/// 生物识别能力探测结果
public struct BiometricInfo: Codable, Equatable {
    /// 是否可立即使用生物识别（硬件就绪且已录入）
    public let available: Bool
    /// 生物识别类型："touchID" | "faceID" | "opticID" | "none"
    public let biometryType: String
    /// 生物识别不可用时能否降级为系统密码认证（.deviceOwnerAuthentication）
    public let fallbackAvailable: Bool

    public init(available: Bool, biometryType: String, fallbackAvailable: Bool) {
        self.available = available
        self.biometryType = biometryType
        self.fallbackAvailable = fallbackAvailable
    }
}

/// 第一关认证成功后签发的结果
public struct AuthStep1Result: Equatable {
    /// 120 秒有效的一次性令牌，供 WebBridge 在第二关（主密码解锁）强制校验并消费
    public let token: String
    /// 颁发方法："touchID" | "systemPassword"
    public let method: String

    public init(token: String, method: String) {
        self.token = token
        self.method = method
    }
}

/// 第一关认证错误
public enum AuthError: Error {
    /// 本机既无可用生物识别，也无法降级到系统密码认证
    case policyUnavailable(String)
    /// 系统认证失败或被用户取消
    case authenticationFailed(String?)
}

// MARK: - 服务

/// 双认证第一关：本地系统认证（Touch ID 优先，系统密码降级）+ 短时效一次性 step1Token
///
/// 安全约定：
/// - 每次认证使用全新 LAContext 且 `touchIDAuthenticationAllowableReuseDuration = 0`，
///   确保每次解锁都必须重新认证，不享受系统级 Touch ID 复用；
/// - 认证成功仅签发 120 秒有效的一次性令牌，令牌被第二关消费后立即失效；
///   `lock()` 时机由上层调用 `invalidateAllTokens()` 清空全部令牌。
public final class AuthService {

    /// step1Token 有效期（秒）
    public static let step1TokenValiditySeconds: TimeInterval = 120

    /// 保护 pendingTokens 的锁
    private let stateLock = NSLock()

    /// 已签发未消费的令牌（含颁发方法与过期时间）
    private struct PendingToken {
        let value: String
        let method: String
        let expiresAt: Date
    }

    private var pendingTokens: [PendingToken] = []

    public init() {}

    // MARK: - 能力探测

    /// 探测本机生物识别能力与降级通道（纯查询，不弹任何 UI）
    public func biometricCapability() -> BiometricInfo {
        // biometryType 只有在调用过 canEvaluatePolicy 之后才有意义
        let biometryContext = LAContext()
        var biometryError: NSError?
        let biometryAvailable = biometryContext.canEvaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            error: &biometryError
        )
        let biometryType: String
        switch biometryContext.biometryType {
        case .touchID: biometryType = "touchID"
        case .faceID: biometryType = "faceID"
        case .opticID: biometryType = "opticID"
        default: biometryType = "none"
        }

        let fallbackContext = LAContext()
        var fallbackError: NSError?
        let fallbackAvailable = fallbackContext.canEvaluatePolicy(
            .deviceOwnerAuthentication,
            error: &fallbackError
        )
        return BiometricInfo(
            available: biometryAvailable,
            biometryType: biometryType,
            fallbackAvailable: fallbackAvailable
        )
    }

    // MARK: - 第一关认证

    /// 执行第一关系统认证，成功后签发一次性 step1Token
    ///
    /// 优先 `.deviceOwnerAuthenticationWithBiometrics`（Touch ID）；
    /// 设备不支持或未录入生物识别时降级为 `.deviceOwnerAuthentication`（macOS 系统密码）。
    /// completion 可能在任意后台线程回调。
    public func authenticateStep1(
        reason: String,
        completion: @escaping (Result<AuthStep1Result, AuthError>) -> Void
    ) {
        // 每次认证都使用全新 LAContext，且禁止 Touch ID 复用间隔，确保每次解锁必须重新认证
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0

        var biometryError: NSError?
        let biometryAvailable = context.canEvaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            error: &biometryError
        )

        let policy: LAPolicy
        let method: String
        if biometryAvailable {
            policy = .deviceOwnerAuthenticationWithBiometrics
            method = "touchID"
        } else {
            // 生物识别不可用（无硬件/未录入）：降级为系统密码认证
            var fallbackError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &fallbackError) else {
                completion(.failure(.policyUnavailable(
                    fallbackError?.localizedDescription ?? biometryError?.localizedDescription ?? "无可用认证策略"
                )))
                return
            }
            policy = .deviceOwnerAuthentication
            method = "systemPassword"
        }

        context.evaluatePolicy(policy, localizedReason: reason) { [weak self] success, error in
            guard success, let self = self else {
                completion(.failure(.authenticationFailed(error?.localizedDescription)))
                return
            }
            let token = self.issueToken(method: method)
            completion(.success(AuthStep1Result(token: token, method: method)))
        }
    }

    // MARK: - 令牌管理

    /// 消费一次性 step1Token：存在且未过期则移除并返回 true，否则返回 false
    @discardableResult
    public func consumeStep1Token(_ token: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let now = Date()
        pendingTokens.removeAll { $0.expiresAt <= now }
        guard let index = pendingTokens.firstIndex(where: { $0.value == token }) else {
            return false
        }
        pendingTokens.remove(at: index)
        return true
    }

    /// 清空全部已签发令牌（上锁时调用，确保残留令牌不能继续解锁第二关）
    public func invalidateAllTokens() {
        stateLock.lock()
        defer { stateLock.unlock() }
        pendingTokens.removeAll()
    }

    /// 单测辅助：不经过系统认证直接签发一枚令牌（internal，仅同模块可用）
    func issueTokenForTesting() -> String {
        issueToken(method: "systemPassword")
    }

    /// 签发短时效一次性令牌（UUID 有 122 bit 随机性，足够充当一次性令牌）
    private func issueToken(method: String) -> String {
        let token = UUID().uuidString
        stateLock.lock()
        defer { stateLock.unlock() }
        pendingTokens.removeAll { $0.expiresAt <= Date() }
        pendingTokens.append(
            PendingToken(
                value: token,
                method: method,
                expiresAt: Date().addingTimeInterval(Self.step1TokenValiditySeconds)
            )
        )
        return token
    }
}
