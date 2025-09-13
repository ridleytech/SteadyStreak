//
//  CloudSyncService.swift
//  SteadyStreak
//
//  Created by Randall Ridley on 8/29/25.
//

import Foundation
import SwiftData

#if canImport(GoogleSignIn)
import GoogleSignIn
#endif

#if canImport(UIKit)
import UIKit
#endif

// MARK: - DTOs used for export

struct ExerciseDTO: Codable {
    let id: UUID
    let name: String
    let dailyGoal: Int
    let scheduledWeekdays: [Int]
    let createdAt: Date
    let isArchived: Bool
}

struct MacroGoalDTO: Codable {
    let id: UUID
    let exerciseID: UUID // 🔧 ensure your MacroGoal has exerciseID (UUID)
    let targetTotal: Int // 🔧 ensure targetTotal is Int? on model; we coalesce below
    let completionDate: String // 🔧 stored as String on model; we coalesce below
}

struct RepEntryDTO: Codable {
    let id: UUID
    let exerciseID: UUID
    let date: Date
    let count: Int
}

struct ExportPayload: Codable {
    let userId: String
    let generatedAt: Date
    let exercises: [ExerciseDTO]
    let macroGoals: [MacroGoalDTO]
    let repEntries: [RepEntryDTO]
}

// MARK: - Auth DTO returned by Lambda

struct AuthSession: Codable {
    let userId: String
    let token: String
}

// MARK: - Errors

enum CloudSyncError: Error, LocalizedError {
    case notConfigured
    case notSignedIn
    case invalidURL
    case encodingFailed
    case server(String)
    case unknown
    case googleSignInNotAvailable
    case presenterUnavailable

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Cloud sync is not configured. Set the API base URL."
        case .notSignedIn: return "Please sign in to sync."
        case .invalidURL: return "Invalid endpoint."
        case .encodingFailed: return "Failed to encode payload."
        case .server(let m): return "Server error: \(m)"
        case .unknown: return "Unknown error."
        case .googleSignInNotAvailable: return "Google Sign-In SDK not linked."
        case .presenterUnavailable: return "Unable to find a presenter for Google Sign-In."
        }
    }
}

// MARK: - Service

enum CloudSyncService {
    // If not set via configure(), we’ll read APIBaseURL from Info.plist
    private static var baseURLOverride: URL?

    // Keychain accounts
    private static let tokenAccount = "auth.token"
    private static let userIdAccount = "auth.userId"

    // MARK: Configure

    /// Optionally override the API base URL (else we read Info.plist → APIBaseURL)
    static func configure(baseURL: URL) {
        baseURLOverride = baseURL
    }

    // MARK: Session (Keychain-backed)

    static var currentUserId: String? {
        guard let data = KeychainHelper.load(account: userIdAccount),
              let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static var currentToken: String? {
        guard let data = KeychainHelper.load(account: tokenAccount),
              let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static func isSignedIn() -> Bool {
        currentUserId != nil && currentToken != nil
    }

    static func signOut() {
        KeychainHelper.delete(account: userIdAccount)
        KeychainHelper.delete(account: tokenAccount)
    }

    // MARK: Auth (App Attest protected)

    /// Email + password signup via /users/signup (App Attest headers)
    static func signUp(email: String, password: String) async throws {
        let body: [String: Any] = ["email": email, "password": password]
        let session: AuthSession = try await postProtectedJSON(
            path: "/users/signup",
            method: "POST",
            jsonBody: body,
            decode: AuthSession.self,
            needsBearer: false
        )
        persist(session: session)
    }

    /// Email + password login via /users/login (App Attest headers)
    static func signIn(email: String, password: String) async throws {
        let body: [String: Any] = ["email": email, "password": password]
        let session: AuthSession = try await postProtectedJSON(
            path: "/users/login",
            method: "POST",
            jsonBody: body,
            decode: AuthSession.self,
            needsBearer: false
        )
        persist(session: session)
    }

    /// Google Sign-In via /users/google (App Attest headers)
    static func signInWithGoogle(presenting presenter: AnyObject?) async throws {
        #if canImport(GoogleSignIn)
        guard let presenterVC = (presenter as? UIViewController) ?? topViewController() else {
            throw CloudSyncError.presenterUnavailable
        }
        let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenterVC)
        guard let idToken = result.user.idToken?.tokenString else {
            throw CloudSyncError.unknown
        }
        let session: AuthSession = try await postProtectedJSON(
            path: "/users/google",
            method: "POST",
            jsonBody: ["idToken": idToken],
            decode: AuthSession.self,
            needsBearer: false
        )
        persist(session: session)
        #else
        throw CloudSyncError.googleSignInNotAvailable
        #endif
    }

    // MARK: Export & Sync (App Attest protected)

    /// Build the JSON payload from SwiftData
    static func makeExportPayload(context: ModelContext) throws -> ExportPayload {
        guard let userId = currentUserId else { throw CloudSyncError.notSignedIn }

        // Exercises
        let exercises: [Exercise] = try context.fetch(FetchDescriptor<Exercise>())
        let exerciseDTOs = exercises.map { ex in
            ExerciseDTO(
                id: ex.id,
                name: ex.name,
                dailyGoal: ex.dailyGoal,
                scheduledWeekdays: ex.scheduledWeekdays,
                createdAt: ex.createdAt,
                isArchived: ex.isArchived
            )
        }

        // MacroGoals
        let macroGoals: [MacroGoal] = (try? context.fetch(FetchDescriptor<MacroGoal>())) ?? []
        let macroDTOs = macroGoals.map { m in
            MacroGoalDTO(
                id: m.id,
                exerciseID: m.exerciseID, // 🔧 ensure property exists on your model
                targetTotal: m.targetTotal ?? 0, // coalesce Int?
                completionDate: m.completionDate ?? "" // coalesce String?
            )
        }

        // Rep entries (skip ones missing exercise)
        let repEntries: [RepEntry] = (try? context.fetch(FetchDescriptor<RepEntry>())) ?? []
        let repDTOs: [RepEntryDTO] = repEntries.compactMap { r in
            guard let ex = r.exercise else { return nil }
            return RepEntryDTO(
                id: r.id,
                exerciseID: ex.id,
                date: r.date,
                count: r.currentTotal
            )
        }

        return ExportPayload(
            userId: userId,
            generatedAt: Date(),
            exercises: exerciseDTOs,
            macroGoals: macroDTOs,
            repEntries: repDTOs
        )
    }

    /// POST /sync with Bearer token (App Attest headers)
    static func sync(context: ModelContext) async throws {
        guard let token = currentToken else { throw CloudSyncError.notSignedIn }
        let payload = try makeExportPayload(context: context)
        _ = try await postProtectedJSON(
            path: "/sync",
            method: "POST",
            encodableBody: payload,
            decode: EmptyDecodable.self,
            needsBearer: true,
            bearer: token
        )
    }

    // MARK: - Internal helpers

    private static func persist(session: AuthSession) {
        KeychainHelper.save(Data(session.userId.utf8), account: userIdAccount)
        KeychainHelper.save(Data(session.token.utf8), account: tokenAccount)
    }

    @inline(__always)
    private static func ensureBaseURL() throws -> URL {
        if let u = baseURLOverride { return u }
        if let api = Bundle.main.object(forInfoDictionaryKey: "APIBaseURL") as? String,
           let url = URL(string: api) { return url }
        throw CloudSyncError.notConfigured
    }

    // MARK: App Attest signing (mirrors your estimatePlanProtected flow)

    /// Configure AppAttestClient, register if needed, and return signed headers for (method, path, body).
    private static func attestSignedHeaders(method: String, path: String, body: Data) async throws -> (baseURL: URL, signed: [String: String]) {
        let base = try ensureBaseURL()

        // Same endpoints you used before:
        var cfg = AppAttestClient.Config(apiBaseURL: base)
        cfg.noncePath = "/nonce"
        cfg.registerPath = "/register"
        AppAttestClient.shared.configure(cfg)

        // Ensure we have an App Attest key
        try await AppAttestClient.shared.registerIfNeeded()

        // The *signed* path must include leading slash and match Lambda verifier
        let signedPath = path.hasPrefix("/") ? path : "/\(path)"

        // Produce signed headers tied to this exact request body
        let headers = try await AppAttestClient.shared.signedHeaders(
            method: method,
            path: signedPath,
            body: body
        )
        return (base, headers)
    }

    // MARK: Protected POST helpers

    /// POST JSON with App Attest headers; body can be [String: Any] OR Encodable

    private static func postProtectedJSON<R: Decodable>(
        path: String,
        method: String = "POST",
        jsonBody: [String: Any],
        decode: R.Type,
        needsBearer: Bool,
        bearer: String? = nil
    ) async throws -> R {
        let bodyData = try JSONSerialization.data(withJSONObject: jsonBody, options: [])
        return try await postProtectedJSON(path: path, method: method, bodyData: bodyData, decode: R.self, needsBearer: needsBearer, bearer: bearer)
    }

    private static func postProtectedJSON<T: Encodable, R: Decodable>(
        path: String,
        method: String = "POST",
        encodableBody: T,
        decode: R.Type,
        needsBearer: Bool,
        bearer: String? = nil
    ) async throws -> R {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let bodyData = try encoder.encode(encodableBody)
        return try await postProtectedJSON(path: path, method: method, bodyData: bodyData, decode: R.self, needsBearer: needsBearer, bearer: bearer)
    }

    private static func postProtectedJSON<R: Decodable>(
        path: String,
        method: String,
        bodyData: Data,
        decode: R.Type,
        needsBearer: Bool,
        bearer: String?
    ) async throws -> R {
        // 1) Build signed headers via App Attest
        let (base, signed) = try await attestSignedHeaders(method: method, path: path, body: bodyData)

        // 2) Build request URL safely (no double slashes)
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let url = base.appendingPathComponent(clean)

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // 3) Attach App Attest headers (nonce + assertion etc.)
        signed.forEach { k, v in req.setValue(v, forHTTPHeaderField: k) }

        // 4) Include Bearer (for /sync)
        if needsBearer {
            guard let tok = bearer ?? currentToken else { throw CloudSyncError.notSignedIn }
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }

        // 5) Fire
        let (data, resp) = try await URLSession.shared.data(for: req)
        try validate(resp: resp, data: data)

        if R.self == EmptyDecodable.self { return EmptyDecodable() as! R }
        return try JSONDecoder().decode(R.self, from: data)
    }

    private static func validate(resp: URLResponse, data: Data) throws {
        guard let http = resp as? HTTPURLResponse else { throw CloudSyncError.unknown }
        guard (200 ..< 300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "Status \(http.statusCode)"
            throw CloudSyncError.server(msg)
        }
    }

    // Empty marker type for endpoints that don’t return a JSON body
    private struct EmptyDecodable: Decodable {}

    // MARK: UI helpers

    #if canImport(UIKit)
    private static func topViewController(base: UIViewController? = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap { $0.windows }
        .first { $0.isKeyWindow }?.rootViewController) -> UIViewController?
    {
        if let nav = base as? UINavigationController {
            return topViewController(base: nav.visibleViewController)
        } else if let tab = base as? UITabBarController, let selected = tab.selectedViewController {
            return topViewController(base: selected)
        } else if let presented = base?.presentedViewController {
            return topViewController(base: presented)
        }
        return base
    }
    #endif
}
