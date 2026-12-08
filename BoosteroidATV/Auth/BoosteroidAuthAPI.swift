import CryptoKit
import Foundation

// MARK: - Boosteroid Auth API
//
// CONFIRMED 2026-07-27/28 by capturing the real Android TV app's own traffic
// (Frida SSL-pinning bypass + mitmproxy):
// a direct, Turnstile-free email/password login via POST /api/v1/auth/login
// — exactly what that app's own "Sign in Manually" screen does. This
// replaced an earlier browser-plus-cookie-paste flow entirely (tvOS ships no
// WebKit at all, so an in-app browser was never possible; the REST login
// below needs no browser either way).
//
// The response sets the SAME cookies (access_token, refresh_token,
// boosteroid_auth, boosteroid_session) the rest of the app's REST calls
// already rely on (see BoosteroidClient, which is cookie-session
// authenticated, not bearer-token authenticated — Origin/Referer matter
// there for Laravel/Sanctum-style cookie-session checks).
actor BoosteroidAuthAPI {
    // Ephemeral + httpShouldHandleCookies = false below: URLSession's default
    // behavior merges any cookies already sitting in HTTPCookieStorage.shared
    // into every request's Cookie header, on top of whatever we set manually.
    // An ephemeral session never touches the shared cookie jar, so exactly
    // (and only) the header we set is what gets sent.
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["User-Agent": BoosteroidAuth.userAgent]
        return URLSession(configuration: config)
    }()

    /// CONFIRMED 2026-07-27 by capturing the real Android TV app's traffic
    /// (Frida SSL-pinning bypass + mitmproxy):
    /// a direct, Turnstile-free email/password login — exactly what that
    /// app's own "Sign in Manually" button does. Response body:
    /// {"data":{"user":{id,name,email,avatar,...},"access_token":"Bearer ...",
    /// "refresh_token":"...","expires_in":"yyyy-MM-dd HH:mm:ss",...}}, PLUS
    /// Set-Cookie headers for access_token/refresh_token/boosteroid_auth/
    /// boosteroid_session — the same cookies BoosteroidClient's existing
    /// cookie-based REST calls already need, so nothing else changes.
    func login(email: String, password: String) async throws -> AuthSession {
        guard let url = URL(string: BoosteroidAuth.apiBaseUrl + "/api/v1/auth/login") else {
            throw AuthError.loginFailed("Invalid login endpoint URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // REAL FIRST ATTEMPT (2026-07-28) with only Content-Type/Accept set
        // failed: "something wrong with your data" — a generic-sounding
        // rejection, not a credentials error. The shared `session` above sets
        // a DESKTOP BROWSER User-Agent (needed elsewhere for cookie/Cloudflare
        // compatibility), which this endpoint's backend likely branches on to
        // decide whether to require a Turnstile token — a browser UA hitting
        // this Turnstile-free native-app route may simply get refused. These
        // headers override that per-request with the exact values captured
        // from the real Android TV app, so this call presents as that same
        // recognized client. `device-info`
        // and `device-name` describe the ANDROID EMULATOR the capture ran on
        // (not a real tvOS device) — using them verbatim maximizes the odds
        // of matching a known-accepted signature; TODO(protocol): swap in
        // real Apple TV device info once it's confirmed these fields aren't
        // validated/pinned to a specific value.
        //
        // Reverse-verified against the official Android TV v.2.5.11 app.
        // This is a 17-bit SHA-512 proof-of-work over lowercased email +
        // password, not a fixed client/version constant. The credentials and
        // intermediate digest stay in memory and are never logged.
        let nonce = Self.makeNonce(email: email, password: password)
        request.setValue(String(nonce), forHTTPHeaderField: "x-nonce-17")
        // Google Play currently serves v.2.5.11.tv (released 2026-07-29).
        // Boosteroid rejects retired native-client versions with the same
        // generic 142299 response it uses for bad credentials, so keep this
        // fingerprint aligned with the currently supported TV release.
        request.setValue("BoosteroidAndroidTVClient v.2.5.11.tv; Android 14; sdk_gphone64_arm64", forHTTPHeaderField: "User-Agent")
        request.setValue("emu64a sdk_gphone64_arm64 34", forHTTPHeaderField: "device-name")
        request.setValue("", forHTTPHeaderField: "device-uniq-id")
        request.setValue("en-US", forHTTPHeaderField: "accept-language")
        request.setValue(
            #"{"brand":"google","chip":" ","device":"emu64a","hardware":"ranchu","manufacturer":"Google","model":"sdk_gphone64_arm64","name":"UE1A.230829.050","product":"sdk_gphone64_arm64"}"#,
            forHTTPHeaderField: "device-info"
        )
        request.setValue("boosteroid_entrypoint_source=1;boosteroid_entrypoint_page=1", forHTTPHeaderField: "Cookie")
        let body: [String: Any] = [
            "client_id": BoosteroidAuth.clientId,
            "client_secret": BoosteroidAuth.clientSecret,
            "email": email,
            "password": password,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AuthError.loginFailed("Couldn't reach Boosteroid: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw AuthError.loginFailed("No HTTP response.")
        }
        guard http.statusCode == 200 else {
            // DEBUG (2026-07-28): surfacing the FULL raw body — including
            // error_code/error_number, not just the human-readable message —
            // because two different real failures ("something wrong with
            // your data", then "we could not find those credentials" after
            // fixing headers) both needed the numeric code to tell apart
            // "wrong password" from "wrong client_id/client_secret pairing"
            // from "missing required x-nonce-17" from something else
            // entirely. Now confirmed working end-to-end; kept as-is since a
            // full body is still more useful than a trimmed one for whatever
            // shows up next (expired account, wrong region, etc.).
            let bodyText = String(data: data, encoding: .utf8) ?? "<non-UTF8 body, \(data.count) bytes>"

            // A 403 containing Boosteroid's suspicious-activity message is
            // an account/device/network protection response, not a bad
            // password. Do not expose the raw response or encourage repeated
            // attempts: retrying may prolong the server-side restriction.
            if http.statusCode == 403,
               bodyText.lowercased().contains("suspicious activity")
            {
                throw AuthError.securityBlocked
            }

            // The server answers "credentials not found" for several quite
            // different situations, and on its own that reads as a typo — so
            // people retry the same thing instead of checking the two causes
            // that actually turn up. Both are from real reports: someone
            // signing in with a different email than the one their Boosteroid
            // account uses, and accounts created through the "Continue with
            // Google" option on Boosteroid's own sign-in page (see
            // AuthCore.loginStartUrl), which have no password at all and so
            // can never authenticate through this route. The raw body is
            // still appended — it's what tells this apart from a genuinely
            // wrong password.
            if bodyText.contains("142299") || bodyText.lowercased().contains("could not find those credentials") {
                throw AuthError.loginFailed(
                    "Boosteroid didn't accept that email and password. Two things to check:\n\n"
                    + "• Use the same email you sign in with on cloud.boosteroid.com — not another address you own.\n"
                    + "• If you signed up with \"Continue with Google\", your account has no password. "
                    + "Set one on cloud.boosteroid.com first, then sign in here with it.\n\n(\(bodyText))")
            }
            throw AuthError.loginFailed("HTTP \(http.statusCode): \(bodyText)")
        }
        guard let dto = try? JSONDecoder().decode(BoosteroidLoginResponseDTO.self, from: data) else {
            let bodyPreview = String(data: data.prefix(300), encoding: .utf8) ?? "<non-UTF8 body>"
            throw AuthError.loginFailed("Unexpected response shape from /api/v1/auth/login: \(bodyPreview)")
        }

        var cookies: [String: String] = [:]
        if let headerFields = http.allHeaderFields as? [String: String] {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url) {
                cookies[cookie.name] = cookie.value
            }
        }

        let user = AuthUser(
            userId: String(dto.data.user.id),
            displayName: dto.data.user.name,
            email: dto.data.user.email,
            avatarUrl: dto.data.user.avatar,
            membershipTier: "unknown"
        )
        let tokens = AuthTokens(
            accessToken: dto.data.accessToken,
            refreshToken: dto.data.refreshToken,
            sessionCookies: cookies.isEmpty ? nil : cookies,
            expiresAt: Self.parseExpiresIn(dto.data.expiresIn) ?? Date().addingTimeInterval(12 * 60 * 60)
        )
        return AuthSession(tokens: tokens, user: user)
    }

    /// Matches the official Android TV client's `X-Nonce-17` calculation:
    /// SHA-512(bigEndianCounter || UTF8(lowercaseEmail + password)) must have
    /// its first 17 bits clear. The first matching counter is sent as decimal.
    private static func makeNonce(email: String, password: String) -> UInt32 {
        let credentialBytes = Data((email.lowercased() + password).utf8)

        for counter in UInt32.zero...UInt32(Int32.max) {
            var bigEndianCounter = counter.bigEndian
            var candidate = Data(bytes: &bigEndianCounter, count: MemoryLayout<UInt32>.size)
            candidate.append(credentialBytes)

            let digest = Array(SHA512.hash(data: candidate))
            if digest[0] == 0,
               digest[1] == 0,
               digest[2] & 0x80 == 0
            {
                return counter
            }
        }

        // The official client uses -1 if no solution is found. The search
        // space makes that practically unreachable; preserve the bit pattern.
        return UInt32.max
    }

    /// `expires_in` is misleadingly named — CONFIRMED (live capture) it's an
    /// absolute "yyyy-MM-dd HH:mm:ss" timestamp (UTC, matching the response's
    /// own `Date` header), not a duration in seconds.
    private static func parseExpiresIn(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: raw)
    }

    /// TODO(protocol): no known refresh mechanism yet. Once cookies/tokens expire,
    /// AuthManager currently just forces the user back through login().
    func refresh(_ session: AuthSession) async throws -> AuthSession {
        throw AuthError.tokenRefreshFailed("No refresh mechanism known yet for Boosteroid — re-login required.")
    }
}

/// CONFIRMED 2026-07-27 response shape for POST /api/v1/auth/login (captured
/// from the real Android TV app). Reuses BoosteroidUserResponseDTO.Payload's
/// shape for the nested user object (SessionState.swift) since it's the same
/// {id,name,email,avatar} fields as GET /api/v1/user.
private nonisolated struct BoosteroidLoginResponseDTO: Decodable {
    struct DataDTO: Decodable {
        let user: BoosteroidUserResponseDTO.Payload
        let accessToken: String
        let refreshToken: String
        let expiresIn: String

        enum CodingKeys: String, CodingKey {
            case user
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }
    let data: DataDTO
}
