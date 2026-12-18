import Foundation
import os
import Supabase

enum CoreAuthError: LocalizedError {
    case missingSupabaseEnvironment
    case invalidSupabaseURL
    case missingProfile
    case missingRefreshToken
    case sessionExpired
    /// La cuenta tiene verificación en dos pasos y esta sesión entró solo con
    /// la clave (aal1). Supabase cierra esas sesiones cada vez que la cuenta
    /// escribe su código en otro lado, así que hay que entrar con el código.
    case mfaReauthRequired
    case missingMfaFactor
    case invalidMfaCode

    var errorDescription: String? {
        switch self {
        case .missingSupabaseEnvironment:
            return "Supabase URL and anon key are required before login."
        case .invalidSupabaseURL:
            return "Invalid Supabase project URL."
        case .missingProfile:
            return "This user does not have an Azank profile."
        case .missingRefreshToken:
            return "The saved session cannot be refreshed. Please sign in again."
        case .sessionExpired:
            return "Tu sesión expiró. Vuelve a iniciar sesión."
        case .mfaReauthRequired:
            return "Tu cuenta tiene verificación en dos pasos. Vuelve a entrar con tu clave y el código de Google Authenticator."
        case .missingMfaFactor:
            return "Tu cuenta no tiene un autenticador activo."
        case .invalidMfaCode:
            return "El código no es válido o ya venció. Escribe el que muestra ahora la app."
        }
    }
}

struct CoreAuthenticatedProfile: Decodable {
    var id: String
    var fullName: String?
    var avatarURLString: String?
    var empresaId: Int?
    var roleId: Int?
    var clientId: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case fullName = "full_name"
        case avatarURLString = "avatar_url"
        case empresaId = "empresa_id"
        case roleId = "rol_id"
        case clientId = "client_id"
    }
}

struct CoreLoginResult {
    var configuration: CoreAppConfiguration
    var profile: CoreAuthenticatedProfile
}

enum CoreLoginOutcome {
    case signedIn(CoreLoginResult)
    /// Clave correcta; falta el código de 6 dígitos del autenticador.
    case needsMfaCode
}

final class CoreAuthService {
    private let configuration: CoreAppConfiguration
    private let client: SupabaseClient

    init(configuration: CoreAppConfiguration) throws {
        guard !configuration.supabaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !configuration.anonKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CoreAuthError.missingSupabaseEnvironment
        }
        guard let url = URL(string: configuration.supabaseURL) else {
            throw CoreAuthError.invalidSupabaseURL
        }

        self.configuration = configuration
        client = Self.sharedClient(url: url, anonKey: configuration.anonKey)
    }

    /// supabase-swift nunca libera un `SupabaseClient` (su tarea de eventos de
    /// auth lo retiene) y cada uno arranca su propio bucle de auto-refresco al
    /// volver la app a primer plano. Uno nuevo por refresco acumulaba bucles
    /// que rotaban el refresh token a espaldas de la app y agotaban el límite
    /// de peticiones de Supabase. Se comparte uno por proyecto y sin
    /// auto-refresco: la app ya refresca la sesión (`ensureFreshSession`).
    nonisolated private static let clients = OSAllocatedUnfairLock<[String: SupabaseClient]>(initialState: [:])

    nonisolated private static func sharedClient(url: URL, anonKey: String) -> SupabaseClient {
        clients.withLock { clients in
            let key = "\(url.absoluteString)|\(anonKey)"
            if let existing = clients[key] {
                return existing
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom(decodeDate)
            let created = SupabaseClient(
                supabaseURL: url,
                supabaseKey: anonKey,
                options: SupabaseClientOptions(
                    db: .init(schema: "public", decoder: decoder),
                    auth: .init(autoRefreshToken: false)
                )
            )
            clients[key] = created
            return created
        }
    }

    func login(email: String, password: String) async throws -> CoreLoginOutcome {
        let session = try await client.auth.signIn(email: email, password: password)
        if Self.needsMfa(session) {
            // La sesión aal1 queda guardada en el cliente compartido; con ella se
            // pide el código en `verifyMfaCode`.
            return .needsMfaCode
        }
        return .signedIn(try await finishLogin(session: session))
    }

    /// Segundo paso del login: sube la sesión a aal2 con el código TOTP. Una
    /// sesión aal2 no se cierra cuando la cuenta verifica su código en el portal.
    func verifyMfaCode(_ rawCode: String) async throws -> CoreLoginResult {
        let code = rawCode.filter(\.isNumber)
        guard code.count == 6 else { throw CoreAuthError.invalidMfaCode }
        let factors = try await client.auth.mfa.listFactors()
        guard let factor = factors.totp.first else { throw CoreAuthError.missingMfaFactor }
        let session: Session
        do {
            session = try await client.auth.mfa.challengeAndVerify(
                params: MFAChallengeAndVerifyParams(factorId: factor.id, code: code)
            )
        } catch let error as AuthError
            where error.errorCode == .mfaVerificationFailed || error.errorCode == .mfaChallengeExpired {
            throw CoreAuthError.invalidMfaCode
        }
        return try await finishLogin(session: session)
    }

    /// Descarta la sesión a medio entrar (clave sí, código no).
    func cancelPendingLogin() async {
        try? await client.auth.signOut(scope: .local)
    }

    private func finishLogin(session: Session) async throws -> CoreLoginResult {
        let profiles: [CoreAuthenticatedProfile] = try await client
            .from("profiles")
            .select("id,full_name,avatar_url,empresa_id,rol_id,client_id")
            .eq("id", value: session.user.id.uuidString)
            .limit(1)
            .execute()
            .value

        guard let profile = profiles.first else {
            throw CoreAuthError.missingProfile
        }

        var next = configuration
        next.accessToken = session.accessToken
        next.refreshToken = session.refreshToken
        next.userId = profile.id
        next.empresaId = profile.empresaId
        next.displayName = profile.fullName ?? session.user.email ?? ""
        return CoreLoginResult(configuration: next, profile: profile)
    }

    /// ¿La cuenta tiene un autenticador confirmado y esta sesión aún es aal1?
    nonisolated static func needsMfa(_ session: Session) -> Bool {
        let hasVerifiedFactor = (session.user.factors ?? []).contains { $0.status == .verified }
        return hasVerifiedFactor && accessTokenAal(session.accessToken) != "aal2"
    }

    nonisolated private static func accessTokenAal(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return payload["aal"] as? String
    }

    func refreshSession() async throws -> CoreAppConfiguration {
        let refreshToken = configuration.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !refreshToken.isEmpty else {
            throw CoreAuthError.missingRefreshToken
        }

        let session: Session
        do {
            session = try await client.auth.refreshSession(refreshToken: refreshToken)
        } catch AuthError.sessionMissing {
            throw CoreAuthError.sessionExpired
        } catch let error as AuthError where Self.sessionEndingCodes.contains(error.errorCode) {
            // Supabase rechazó el refresh token (ya usado, revocado o la sesión
            // cerrada): reintentar no sirve, hay que volver a iniciar sesión.
            // Ese rechazo llega como error de API con código, no como
            // `sessionMissing`; sin este caso la app reintentaba para siempre.
            throw CoreAuthError.sessionExpired
        }
        // Sesión abierta solo con la clave en una cuenta con dos pasos: Supabase
        // la cierra la próxima vez que la cuenta escriba su código en el portal
        // (y la app "se deslogueaba sola"). Se pide entrar con código ya.
        if Self.needsMfa(session) {
            throw CoreAuthError.mfaReauthRequired
        }
        var next = configuration
        next.accessToken = session.accessToken
        next.refreshToken = session.refreshToken
        return next
    }

    nonisolated private static let sessionEndingCodes: [ErrorCode] = [
        .sessionNotFound,
        .sessionExpired,
        .refreshTokenNotFound,
        .refreshTokenAlreadyUsed,
    ]

    nonisolated private static func decodeDate(_ decoder: Decoder) throws -> Date {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: value) { return date }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date: \(value)")
    }
}
