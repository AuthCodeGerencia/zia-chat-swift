import Foundation
import os
import Supabase

enum CoreAuthError: LocalizedError {
    case missingSupabaseEnvironment
    case invalidSupabaseURL
    case missingProfile
    case missingRefreshToken
    case sessionExpired
    case invalidMFACode
    case mfaFactorMissing
    case mfaRateLimited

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
        case .invalidMFACode:
            return "El código no es válido o ya venció. Escribe el que muestra ahora Google Authenticator."
        case .mfaFactorMissing:
            return "Tu cuenta no tiene un autenticador activo."
        case .mfaRateLimited:
            return "Demasiados intentos. Espera un momento."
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
    /// La cuenta tiene Google Authenticator: falta el código para subir la sesión a aal2.
    var mfaRequired = false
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

    func login(email: String, password: String) async throws -> CoreLoginResult {
        let session = try await client.auth.signIn(email: email, password: password)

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
        let mfaRequired = Self.accessTokenAAL(session.accessToken) != "aal2" && Self.hasVerifiedTOTP(session.user)
        return CoreLoginResult(configuration: next, profile: profile, mfaRequired: mfaRequired)
    }

    // MARK: - Verificación en dos pasos (Google Authenticator)
    //
    // Quien la activó en el portal entra con la clave en una sesión aal1.
    // Supabase cierra todas las sesiones aal1 de la cuenta cada vez que esa
    // cuenta escribe su código en el portal: por eso Zia "se cerraba" al rato.
    // Con el código puesto aquí también, la sesión sube a aal2 y no se revoca.

    /// Nivel de la sesión (`aal1`/`aal2`) leído del access token, sin red.
    nonisolated static func accessTokenAAL(_ accessToken: String) -> String? {
        let parts = accessToken.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return payload["aal"] as? String
    }

    nonisolated static func hasVerifiedTOTP(_ user: User) -> Bool {
        (user.factors ?? []).contains { $0.factorType == "totp" && $0.status == .verified }
    }

    /// ¿La sesión guardada es aal1 de una cuenta con autenticador? (sesiones de
    /// versiones anteriores, que entraron solo con la clave).
    func savedSessionNeedsMFA() async throws -> Bool {
        guard Self.accessTokenAAL(configuration.accessToken) != "aal2" else { return false }
        let user = try await client.auth.user(jwt: configuration.accessToken)
        return Self.hasVerifiedTOTP(user)
    }

    /// Escribe el código del autenticador y devuelve la configuración con la sesión aal2.
    func verifyMFA(code rawCode: String) async throws -> CoreAppConfiguration {
        let code = rawCode.filter(\.isNumber)
        guard code.count == 6 else { throw CoreAuthError.invalidMFACode }

        // Tras `login` el cliente ya tiene esta sesión; para una sesión guardada
        // (recién renovada) se carga sin rotar el refresh token.
        if client.auth.currentSession?.accessToken != configuration.accessToken {
            try await client.auth.setSession(
                accessToken: configuration.accessToken,
                refreshToken: configuration.refreshToken
            )
        }

        let factors = try await client.auth.mfa.listFactors()
        guard let factor = factors.totp.first else { throw CoreAuthError.mfaFactorMissing }

        let session: Session
        do {
            session = try await client.auth.mfa.challengeAndVerify(
                params: MFAChallengeAndVerifyParams(factorId: factor.id, code: code)
            )
        } catch let error as AuthError where error.errorCode == .overRequestRateLimit {
            throw CoreAuthError.mfaRateLimited
        } catch {
            throw CoreAuthError.invalidMFACode
        }

        var next = configuration
        next.accessToken = session.accessToken
        next.refreshToken = session.refreshToken
        return next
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
