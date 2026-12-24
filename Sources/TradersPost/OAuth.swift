import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A permission an OAuth app asks for and a token carries. A token acts for one account and only within its scopes.
public struct Scope: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public init(from decoder: any Decoder) throws {
        self.rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public static let readAccount = Scope(rawValue: "read:account")
    public static let readTrading = Scope(rawValue: "read:trading")
    public static let writeConfig = Scope(rawValue: "write:config")
    public static let writeTradingPaper = Scope(rawValue: "write:trading:paper")
    public static let writeTradingLive = Scope(rawValue: "write:trading:live")
    public static let streamMarket = Scope(rawValue: "stream:market")
    public static let streamTrading = Scope(rawValue: "stream:trading")

    /// The scopes to ask for when the app has no reason to ask for more: everything except trading with real money, which an app asks for
    /// on purpose with `writeTradingLive`.
    public static let defaults: [Scope] = [.readAccount, .readTrading, .writeConfig, .writeTradingPaper, .streamMarket, .streamTrading]

    static func join(_ scopes: [Scope]) -> String {
        scopes.map(\.rawValue).joined(separator: " ")
    }

    static func split(_ list: String) -> [Scope] {
        list.split(whereSeparator: \.isWhitespace).map { Scope(rawValue: String($0)) }
    }
}

/// How a confidential app proves itself at the token endpoint.
public enum ClientAuthMethod: String, Sendable {
    /// A public app: it sends only its client id and relies on PKCE.
    case none
    /// `client_id` and `client_secret` in the body of the token request.
    case clientSecretPost = "client_secret_post"
    /// HTTP Basic: the form-encoded id and secret, joined by a colon, in Base64.
    case clientSecretBasic = "client_secret_basic"
}

/// What the OAuth helpers answer when an endpoint refuses the request (RFC 6749 section 5.2: `code` is `invalid_grant`, `invalid_client`,
/// `invalid_scope`, `invalid_target`, `temporarily_unavailable`, ...), when the person refused the approval (`access_denied` on the
/// redirect), or when the redirect is not the answer to this request (`stateMismatch`, `issuerMismatch`). A failure to reach the server is
/// not one: it is a ``TradersPostError`` of kind `connection` or `timeout`.
public struct OAuthError: Error, Sendable, LocalizedError, CustomDebugStringConvertible {
    /// A redirect whose state is not the one of the authorization request: it belongs to another sign-in, so its code is not used.
    public static let stateMismatch = "state_mismatch"
    /// A redirect from another authorization server than the one asked (RFC 9207), or with no issuer.
    public static let issuerMismatch = "issuer_mismatch"
    /// A redirect that carries neither a code nor an error.
    public static let missingCode = "missing_code"
    /// An answer of an OAuth endpoint that is not the JSON the standard describes.
    public static let badResponse = "bad_response"

    /// The `error` of the answer.
    public let code: String
    /// The `error_description`, for a person to read.
    public let description: String
    /// The HTTP status of the answer, 0 for an error found on a redirect.
    public let status: Int
    /// How many seconds the server asked to wait (the 429 of the token endpoint), nil when it did not say.
    public let retryAfter: TimeInterval?
    /// The `WWW-Authenticate` header of the answer, which names the scheme a client must authenticate with.
    public let challenge: String?

    public init(code: String, description: String = "", status: Int = 0, retryAfter: TimeInterval? = nil, challenge: String? = nil) {
        self.code = code
        self.description = description
        self.status = status
        self.retryAfter = retryAfter
        self.challenge = challenge
    }

    public var errorDescription: String? { message }

    /// What `print(error)` and `"\(error)"` show: the ``message``. (`description` is the server's text alone, so the error is not
    /// `CustomStringConvertible`; Swift prints a type that is only `CustomDebugStringConvertible` with this.)
    public var debugDescription: String { message }

    /// `oauth <code>: <description> (HTTP <status>)`: never a token or a secret.
    public var message: String {
        var text = "traderspost: oauth " + code
        if !description.isEmpty { text += ": " + description }
        if status != 0 { text += " (HTTP \(status))" }
        return text
    }
}

/// The app and the server the OAuth helpers talk for.
public struct OAuthConfig: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The API address (`TradersPostClient.defaultBaseURL` when nil). The token and registration endpoints are found under it unless named below.
    public var baseURL: String?
    /// The app: a registered id, or the https address of its client metadata document.
    public var clientID: String
    /// The secret of a confidential app, nil for a public one. Keep it out of source control.
    public var clientSecret: String?
    /// How the secret is sent. The default is `.clientSecretPost` when there is a secret, else `.none`.
    public var clientAuth: ClientAuthMethod?
    /// Sends the requests, for a proxy or a test. The default (nil) is the SDK's own session, which never follows a redirect: a token
    /// request is never repeated at another address, since it carries a secret. A session of yours is yours to configure: on Apple
    /// platforms a redirect is refused for the request, but on Linux the session follows redirects as configured. An answer that is
    /// still a 3xx is an ``OAuthError`` of code `badResponse`.
    /// On Linux, leave this unset: `URLSession` there may send a refresh token twice, which revokes the sign-in. If you need a session
    /// (a proxy, certificate pinning), make a new one, whose delegate refuses redirects, for each refresh or exchange.
    public var session: URLSession?
    /// Seconds a request may take in all before it fails with a timeout error: more than 0 and finite, and capped at 3600 (``OAuth/maxTimeout``).
    /// ``OAuth/init(_:)`` refuses 0, a negative number, NaN and infinity with a `configuration` error.
    public var timeout: TimeInterval
    /// These override the addresses derived from `baseURL`; ``withMetadata(_:)`` sets them from what the server said about itself.
    public var authorizationEndpoint: String?
    public var tokenEndpoint: String?
    public var registrationEndpoint: String?
    /// Certificate authorities to trust besides the system's, as `trustedCertificates:` of the client: a private CA. Not together with
    /// `session:`, and Apple platforms only (on Linux add the CA to the system store).
    public var trustedCertificates: TrustedCertificates?

    public init(
        baseURL: String? = nil,
        clientID: String = "",
        clientSecret: String? = nil,
        clientAuth: ClientAuthMethod? = nil,
        session: URLSession? = nil,
        timeout: TimeInterval = 30,
        authorizationEndpoint: String? = nil,
        tokenEndpoint: String? = nil,
        registrationEndpoint: String? = nil,
        trustedCertificates: TrustedCertificates? = nil
    ) {
        self.baseURL = baseURL
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.clientAuth = clientAuth
        self.session = session
        self.timeout = timeout
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.registrationEndpoint = registrationEndpoint
        self.trustedCertificates = trustedCertificates
    }

    /// Hides the client secret.
    public var description: String {
        "OAuthConfig(baseURL: \(baseURL ?? "default"), clientID: \(clientID), clientSecret: \(clientSecret.map { _ in "<redacted>" } ?? "none"), clientAuth: \(clientAuth?.rawValue ?? "default"))"
    }

    public var debugDescription: String { description }

    /// `dump` shows the redacted text, not the fields.
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }

    /// The configuration with the endpoints the server announced (see ``OAuth/discover()``). An endpoint the document leaves out or
    /// leaves blank never replaces one that was configured.
    public func withMetadata(_ metadata: OAuthMetadata) -> OAuthConfig {
        var copy = self
        if !metadata.authorizationEndpoint.isEmpty { copy.authorizationEndpoint = metadata.authorizationEndpoint }
        if !metadata.tokenEndpoint.isEmpty { copy.tokenEndpoint = metadata.tokenEndpoint }
        if !metadata.registrationEndpoint.isEmpty { copy.registrationEndpoint = metadata.registrationEndpoint }
        return copy
    }
}

/// What the authorization server says about itself (RFC 8414). A field of the wrong JSON type is read as absent.
public struct OAuthMetadata: Sendable, Decodable {
    public let issuer: String
    public let authorizationEndpoint: String
    public let tokenEndpoint: String
    public let registrationEndpoint: String
    public let scopesSupported: [Scope]
    public let responseTypesSupported: [String]
    public let grantTypesSupported: [String]
    public let codeChallengeMethodsSupported: [String]
    public let tokenEndpointAuthMethodsSupported: [String]
    public let authorizationResponseIssParameterSupported: Bool
    public let clientIDMetadataDocumentSupported: Bool

    enum CodingKeys: String, CodingKey {
        case issuer
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case registrationEndpoint = "registration_endpoint"
        case scopesSupported = "scopes_supported"
        case responseTypesSupported = "response_types_supported"
        case grantTypesSupported = "grant_types_supported"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
        case tokenEndpointAuthMethodsSupported = "token_endpoint_auth_methods_supported"
        case authorizationResponseIssParameterSupported = "authorization_response_iss_parameter_supported"
        case clientIDMetadataDocumentSupported = "client_id_metadata_document_supported"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        issuer = (try? c.decodeIfPresent(String.self, forKey: .issuer)) ?? ""
        authorizationEndpoint = (try? c.decodeIfPresent(String.self, forKey: .authorizationEndpoint)) ?? ""
        tokenEndpoint = (try? c.decodeIfPresent(String.self, forKey: .tokenEndpoint)) ?? ""
        registrationEndpoint = (try? c.decodeIfPresent(String.self, forKey: .registrationEndpoint)) ?? ""
        scopesSupported = (try? c.decodeIfPresent([Scope].self, forKey: .scopesSupported)) ?? []
        responseTypesSupported = (try? c.decodeIfPresent([String].self, forKey: .responseTypesSupported)) ?? []
        grantTypesSupported = (try? c.decodeIfPresent([String].self, forKey: .grantTypesSupported)) ?? []
        codeChallengeMethodsSupported = (try? c.decodeIfPresent([String].self, forKey: .codeChallengeMethodsSupported)) ?? []
        tokenEndpointAuthMethodsSupported = (try? c.decodeIfPresent([String].self, forKey: .tokenEndpointAuthMethodsSupported)) ?? []
        authorizationResponseIssParameterSupported = (try? c.decodeIfPresent(Bool.self, forKey: .authorizationResponseIssParameterSupported)) ?? false
        clientIDMetadataDocumentSupported = (try? c.decodeIfPresent(Bool.self, forKey: .clientIDMetadataDocumentSupported)) ?? false
    }

    /// Makes the metadata of a server by hand, for a test or an address that is known.
    public init(
        issuer: String = "", authorizationEndpoint: String = "", tokenEndpoint: String = "", registrationEndpoint: String = "",
        scopesSupported: [Scope] = [], authorizationResponseIssParameterSupported: Bool = false, clientIDMetadataDocumentSupported: Bool = false
    ) {
        self.issuer = issuer
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.registrationEndpoint = registrationEndpoint
        self.scopesSupported = scopesSupported
        self.responseTypesSupported = []
        self.grantTypesSupported = []
        self.codeChallengeMethodsSupported = []
        self.tokenEndpointAuthMethodsSupported = []
        self.authorizationResponseIssParameterSupported = authorizationResponseIssParameterSupported
        self.clientIDMetadataDocumentSupported = clientIDMetadataDocumentSupported
    }
}

/// What the API says about itself as a resource (RFC 9728): which authorization servers issue its tokens. A field of the wrong JSON type
/// is read as absent.
public struct ProtectedResourceMetadata: Sendable, Decodable {
    public let resource: String
    public let authorizationServers: [String]
    public let scopesSupported: [Scope]
    public let bearerMethodsSupported: [String]

    enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
        case scopesSupported = "scopes_supported"
        case bearerMethodsSupported = "bearer_methods_supported"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resource = (try? c.decodeIfPresent(String.self, forKey: .resource)) ?? ""
        authorizationServers = (try? c.decodeIfPresent([String].self, forKey: .authorizationServers)) ?? []
        scopesSupported = (try? c.decodeIfPresent([Scope].self, forKey: .scopesSupported)) ?? []
        bearerMethodsSupported = (try? c.decodeIfPresent([String].self, forKey: .bearerMethodsSupported)) ?? []
    }
}

/// The app the server made. `clientSecret` is in the answer once. Only `client_id` is required: any other field of the wrong JSON type is
/// read as absent, so a surprising field never loses the secret.
public struct RegisteredClient: Sendable, Decodable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let clientID: String
    public let clientSecret: String?
    public let clientIDIssuedAt: Int64
    public let clientSecretExpiresAt: Int64
    public let clientName: String
    public let redirectURIs: [String]
    public let grantTypes: [String]
    public let responseTypes: [String]
    public let tokenEndpointAuthMethod: String

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
        case clientIDIssuedAt = "client_id_issued_at"
        case clientSecretExpiresAt = "client_secret_expires_at"
        case clientName = "client_name"
        case redirectURIs = "redirect_uris"
        case grantTypes = "grant_types"
        case responseTypes = "response_types"
        case tokenEndpointAuthMethod = "token_endpoint_auth_method"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clientID = (try? c.decodeIfPresent(String.self, forKey: .clientID)) ?? ""
        clientSecret = try? c.decodeIfPresent(String.self, forKey: .clientSecret)
        clientIDIssuedAt = (try? c.decodeIfPresent(Int64.self, forKey: .clientIDIssuedAt)) ?? 0
        clientSecretExpiresAt = (try? c.decodeIfPresent(Int64.self, forKey: .clientSecretExpiresAt)) ?? 0
        clientName = (try? c.decodeIfPresent(String.self, forKey: .clientName)) ?? ""
        redirectURIs = (try? c.decodeIfPresent([String].self, forKey: .redirectURIs)) ?? []
        grantTypes = (try? c.decodeIfPresent([String].self, forKey: .grantTypes)) ?? []
        responseTypes = (try? c.decodeIfPresent([String].self, forKey: .responseTypes)) ?? []
        tokenEndpointAuthMethod = (try? c.decodeIfPresent(String.self, forKey: .tokenEndpointAuthMethod)) ?? ""
    }

    /// Makes the app of a stored answer again, for a test or to rebuild what was saved.
    public init(
        clientID: String, clientSecret: String? = nil, clientIDIssuedAt: Int64 = 0, clientSecretExpiresAt: Int64 = 0, clientName: String = "",
        redirectURIs: [String] = [], grantTypes: [String] = [], responseTypes: [String] = [], tokenEndpointAuthMethod: String = ""
    ) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.clientIDIssuedAt = clientIDIssuedAt
        self.clientSecretExpiresAt = clientSecretExpiresAt
        self.clientName = clientName
        self.redirectURIs = redirectURIs
        self.grantTypes = grantTypes
        self.responseTypes = responseTypes
        self.tokenEndpointAuthMethod = tokenEndpointAuthMethod
    }

    /// Hides the secret.
    public var description: String { "RegisteredClient(clientID: \(clientID), clientName: \(clientName), clientSecret: \(clientSecret.map { _ in "<redacted>" } ?? "none"))" }
    public var debugDescription: String { description }

    /// `dump` shows the redacted text, not the fields.
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

/// The JSON an app hosts at its own https address to use that address as its client id, with no registration
/// (`client_id_metadata_document_supported`). The server fetches it when someone first approves the app. It is always a public app.
public struct ClientMetadataDocument: Sendable {
    /// The address the document is served from: https, with a path.
    public var clientID: String
    /// Shown on the approval screen.
    public var clientName: String
    public var redirectURIs: [String]
    public var clientURI: String?
    public var logoURI: String?

    public init(clientID: String, clientName: String, redirectURIs: [String], clientURI: String? = nil, logoURI: String? = nil) {
        self.clientID = clientID
        self.clientName = clientName
        self.redirectURIs = redirectURIs
        self.clientURI = clientURI
        self.logoURI = logoURI
    }

    /// The longest client id (the address of the document) and client name the server accepts.
    static let maxIdentifierLength = 100
    /// The longest redirect URI the server accepts.
    static let maxRedirectLength = 2048

    /// Validates the document as the server does (`src/OAuth/ClientMetadata.php`) and writes it with the fixed fields a public app has:
    /// an https client id of at most 100 bytes with a path and no query, user information, fragment or dot segment; a client name of at
    /// most 100 bytes; 1 to 20 redirect URIs that are https, http on a loopback host, or a private-use scheme with a dot (`com.example.app:/cb`).
    public func json() throws -> Data {
        guard Self.isDocumentAddress(clientID) else {
            throw TradersPostError(kind: .invalidArgument, message: "The client id of a client metadata document is the https address it is served from: at most 100 characters, with a path and no query, user information, fragment or dot segment.")
        }

        guard !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, clientName.utf8.count <= Self.maxIdentifierLength else {
            throw TradersPostError(kind: .invalidArgument, message: "A client metadata document needs a client_name of at most 100 characters.")
        }

        guard (1...20).contains(redirectURIs.count) else {
            throw TradersPostError(kind: .invalidArgument, message: "A client metadata document needs 1 to 20 redirect_uris.")
        }

        for redirect in redirectURIs where !Self.isUsableRedirect(redirect) {
            throw TradersPostError(kind: .invalidArgument, message: "A redirect URI must be https, http on a loopback host, or a private-use scheme such as com.example.app:/callback, with no user information or fragment, and at most 2048 characters.")
        }

        var document: [String: Any] = [
            "client_id": clientID,
            "client_name": clientName,
            "redirect_uris": redirectURIs,
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": ClientAuthMethod.none.rawValue,
        ]

        if let clientURI, !clientURI.isEmpty { document["client_uri"] = clientURI }
        if let logoURI, !logoURI.isEmpty { document["logo_uri"] = logoURI }

        return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// The text between `://` and the first `/`, `?` or `#`, or nil when the address has no authority.
    static func authority(_ address: String) -> Substring? {
        guard let start = address.range(of: "://") else { return nil }
        let rest = address[start.upperBound...]

        return rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
    }

    /// `ClientMetadata::assertDocumentUri`.
    static func isDocumentAddress(_ address: String) -> Bool {
        guard !address.isEmpty, address.utf8.count <= maxIdentifierLength, !OAuth.hasForbiddenCharacter(address),
              !address.contains("?"), !address.contains("#"),
              let parts = URLComponents(string: address), parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              !parts.path.isEmpty, parts.user == nil, parts.password == nil, !(authority(address)?.contains("@") ?? true)
        else {
            return false
        }

        for segment in parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false) {
            let decoded = String(segment).removingPercentEncoding ?? String(segment)
            if decoded == "." || decoded == ".." { return false }
        }

        return true
    }

    private static let browserSchemes: Set<String> = ["javascript", "vbscript", "data", "blob", "file", "filesystem", "about", "ftp", "ws", "wss"]

    /// `RedirectUriPolicy::assertUsable`.
    static func isUsableRedirect(_ address: String) -> Bool {
        guard address.utf8.count <= maxRedirectLength, !OAuth.hasForbiddenCharacter(address), !address.contains("#"),
              let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(), !scheme.isEmpty
        else {
            return false
        }

        let hasAuthority = address.contains("://") && authority(address) != nil
        let host = parts.host ?? ""

        if !hasAuthority || host.isEmpty {
            // A private-use scheme with no authority (RFC 8252 section 7.1): a reverse domain name, and a path.
            return !["http", "https"].contains(scheme) && !browserSchemes.contains(scheme) && scheme.contains(".") && parts.user == nil && !parts.path.isEmpty
        }

        guard parts.user == nil, parts.password == nil, !(authority(address)?.contains("@") ?? false) else { return false }
        if scheme == "http" { return OAuth.isLoopbackHost(host) }

        return !browserSchemes.contains(scheme)
    }
}

/// The sign-in page to send the person to, and what to keep until they come back. Keep `codeVerifier` and `state` where the redirect can
/// find them (a session on the server, never the browser's address).
public struct AuthorizationRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The page to send the person to.
    public let url: URL
    /// To be compared with the `state` of the redirect (``OAuth/parseCallback(_:state:issuer:)`` does).
    public let state: String
    /// The secret half of the PKCE pair; ``OAuth/exchange(code:redirectURI:codeVerifier:resource:)`` sends it.
    public let codeVerifier: String

    /// Makes the request again from what was stored, so the redirect can be read in another process.
    public init(url: URL, state: String, codeVerifier: String) {
        self.url = url
        self.state = state
        self.codeVerifier = codeVerifier
    }

    /// Hides the code verifier.
    public var description: String { "AuthorizationRequest(url: \(url.absoluteString), codeVerifier: <redacted>)" }

    public var debugDescription: String { description }

    /// `dump` shows the redacted text, not the fields.
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

/// What the token endpoint gives: store it, and use `accessToken` as the `token:` of the client.
public struct TokenSet: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let accessToken: String
    /// The `token_type` the server answered, `Bearer` when it named none.
    public let tokenType: String
    /// Renews the access token; it is replaced at each renewal, so store the new one. Empty when the grant has none.
    public let refreshToken: String
    /// What the token may do, which can be less than was asked.
    public let scopes: [Scope]
    /// When the access token stops working, from the time of the answer (nil when the server did not say).
    public let expiresAt: Date?

    public init(accessToken: String, tokenType: String = "Bearer", refreshToken: String = "", scopes: [Scope] = [], expiresAt: Date? = nil) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.refreshToken = refreshToken
        self.scopes = scopes
        self.expiresAt = expiresAt
    }

    /// Whether the access token is past `expiresAt`, or will be within `margin` seconds: renew before a call, not after the 401. A token
    /// with no `expiresAt` never is. Any margin is safe: an enormous one just says expired (the comparison is on the seconds left).
    public func isExpired(margin: TimeInterval = 0) -> Bool {
        guard let expiresAt else { return false }

        return expiresAt.timeIntervalSinceNow <= margin
    }

    /// Hides the tokens.
    public var description: String {
        "TokenSet(scopes: \(Scope.join(scopes)), expiresAt: \(expiresAt.map { ISO8601DateFormatter().string(from: $0) } ?? "none"))"
    }

    public var debugDescription: String { description }

    /// `dump` shows the redacted text, not the fields.
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

/// The sign-in of an app that acts for other people: it builds the authorization request, reads the redirect, trades the code for tokens
/// and renews them. It needs no token and no ``TradersPostClient``: pass the access token it returns as the `token:` of the client.
public struct OAuth: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The sign-in page of the production API.
    public static let defaultAuthorizationURL = "https://app.traderspost.io/oauth/authorize"

    private let config: OAuthConfig
    private let base: String
    private let clientAuth: ClientAuthMethod
    private let transport: OAuthTransport

    /// The longest a request may take, in seconds: a larger ``OAuthConfig/timeout`` is capped at this.
    public static let maxTimeout: TimeInterval = 3600

    /// Makes the helpers for an app. Throws a `configuration` error for a base URL or an endpoint that is empty or not an https address (http is
    /// accepted for `localhost`, `127.0.0.1` and `[::1]` only), that has user information, or that has a space, a control character or a
    /// backslash; for a base URL with a query or a fragment; for a secret method without a secret; and for a timeout that is not more than 0 and finite. A timeout over 3600 seconds is 3600.
    public init(_ config: OAuthConfig) throws {
        var base = config.baseURL ?? TradersPostClient.defaultBaseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }

        // An issuer has no query and no fragment (RFC 8414): the paths are added after it.
        guard Self.isSecureAddress(base), !base.contains("?"), !base.contains("#") else {
            throw TradersPostError.configuration("The base URL of the OAuth helpers must be an https address with no user information, query, fragment, space, control character or backslash (http only for localhost, 127.0.0.1 and [::1]).")
        }

        for (name, address) in [("authorizationEndpoint", config.authorizationEndpoint), ("tokenEndpoint", config.tokenEndpoint), ("registrationEndpoint", config.registrationEndpoint)] {
            if let address, !Self.isSecureAddress(address) {
                throw TradersPostError.configuration("The \(name) of the OAuth helpers must be an https address with no user information, space, control character or backslash (http only for localhost, 127.0.0.1 and [::1]).")
            }
        }

        let secret = config.clientSecret ?? ""
        let method = config.clientAuth ?? (secret.isEmpty ? ClientAuthMethod.none : .clientSecretPost)

        if method != .none, secret.isEmpty {
            throw TradersPostError.configuration("The client authentication method \(method.rawValue) needs a client secret.")
        }

        guard config.timeout > 0, config.timeout.isFinite else {
            throw TradersPostError.configuration("The timeout of the OAuth helpers must be more than 0 seconds and finite (at most \(Int(Self.maxTimeout)) are used).")
        }

        if config.trustedCertificates != nil {
            guard config.session == nil else {
                throw TradersPostError.configuration("trustedCertificates cannot be used with session: a session is yours to configure. Give it the delegate of TrustedCertificates.sessionDelegate() instead.")
            }

            guard TrustedCertificates.isSupportedByURLSession else {
                throw TradersPostError.configuration("trustedCertificates is not supported on this platform: Foundation on Linux cannot add a trust anchor to a URLSession. Add the certificate to the system store (update-ca-certificates).")
            }
        }

        var config = config
        config.timeout = min(config.timeout, Self.maxTimeout)
        self.config = config
        self.base = base
        self.clientAuth = method
        self.transport = OAuthTransport(session: config.session, trustedCertificates: config.trustedCertificates)
    }

    /// Hides the client secret.
    public var description: String { "OAuth(\(config))" }

    public var debugDescription: String { description }

    /// `dump` shows the redacted text, not the fields.
    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }

    /// Whether the text has a space, a control character, a delete or a backslash, which a URL parser and the transport can read differently.
    static func hasForbiddenCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value <= 0x20 || $0.value == 0x7f || $0 == "\\" }
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let lowered = host.lowercased()
        let bare = lowered.hasPrefix("[") && lowered.hasSuffix("]") ? String(lowered.dropFirst().dropLast()) : lowered

        return bare == "localhost" || bare == "127.0.0.1" || bare == "::1"
    }

    /// Whether an address is `https`, or `http` for the machine you are on (`localhost`, `127.0.0.1`, `[::1]`), with a host, no user
    /// information, and no space, control character or backslash.
    static func isSecureAddress(_ address: String) -> Bool {
        guard !hasForbiddenCharacter(address), let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, !(ClientMetadataDocument.authority(address)?.contains("@") ?? true)
        else {
            return false
        }

        if scheme == "https" { return true }

        return scheme == "http" && isLoopbackHost(host)
    }

    /// The host and port of an address, for an error: never the user information.
    static func describe(_ address: String) -> String {
        guard let parts = URLComponents(string: address), let host = parts.host, !host.isEmpty else { return "the address" }
        let shown = host.contains(":") ? "[\(host)]" : host

        return parts.port.map { "\(shown):\($0)" } ?? shown
    }

    // MARK: Discovery and registration

    /// Reads the authorization server's description from the API host (`/.well-known/oauth-authorization-server`).
    /// Fails with an ``OAuthError`` of code `badResponse` when the document does not name this address as its `issuer`, character for
    /// character (RFC 8414 section 3.3): the address is the base URL without the trailing slashes the SDK strips from it, and the issuer
    /// has none either. The error names both.
    public func discover() async throws -> OAuthMetadata {
        let metadata: OAuthMetadata = try await getJSON(base + "/.well-known/oauth-authorization-server")

        guard metadata.issuer == base else {
            throw OAuthError(code: OAuthError.badResponse, description: "The server describes itself as \(Self.otherIssuer(metadata.issuer, than: base)), not \(base).", status: 200)
        }

        return metadata
    }

    /// Reads the API's description as a resource (`/.well-known/oauth-protected-resource`).
    public func protectedResource() async throws -> ProtectedResourceMetadata {
        try await protectedResource(at: base + "/.well-known/oauth-protected-resource")
    }

    /// Reads it from the address a 401 named (see ``resourceMetadataURL(wwwAuthenticate:)``).
    public func protectedResource(at metadataURL: String) async throws -> ProtectedResourceMetadata {
        try await getJSON(metadataURL)
    }

    private static let resourceMetadataParameter = try! NSRegularExpression(pattern: "resource_metadata=\"([^\"]+)\"", options: [.caseInsensitive])

    /// The `resource_metadata` of the `WWW-Authenticate` header of a 401 or 403 (RFC 9728), where a client that knows only the API finds its
    /// authorization server; nil when the header does not carry one.
    public static func resourceMetadataURL(wwwAuthenticate challenge: String) -> String? {
        let range = NSRange(challenge.startIndex..., in: challenge)

        guard let match = resourceMetadataParameter.firstMatch(in: challenge, range: range), let found = Range(match.range(at: 1), in: challenge) else {
            return nil
        }

        return String(challenge[found])
    }

    /// Makes an app (`POST /oauth/register`), with no login and no review.
    public func register(name: String = "", redirectURIs: [String], clientAuth: ClientAuthMethod = .none) async throws -> RegisteredClient {
        guard !redirectURIs.isEmpty else {
            throw TradersPostError(kind: .invalidArgument, message: "An app needs at least one redirect URI.")
        }

        guard clientAuth == .none || clientAuth == .clientSecretPost else {
            throw TradersPostError(kind: .invalidArgument, message: "An app registers with the client authentication method none or client_secret_post.")
        }

        var payload: [String: Any] = ["redirect_uris": redirectURIs, "token_endpoint_auth_method": clientAuth.rawValue]

        if !name.isEmpty { payload["client_name"] = name }

        let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        var request = try makeRequest(Self.nonEmpty(config.registrationEndpoint) ?? base + "/oauth/register", method: "POST")
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let registered: RegisteredClient = try await send(request)

        guard !registered.clientID.isEmpty else {
            throw OAuthError(code: OAuthError.badResponse, description: "The registration answer has no client_id.")
        }

        return registered
    }

    // MARK: PKCE

    /// A random PKCE code verifier (RFC 7636): 43 characters of the unreserved set, from 32 random bytes.
    public static func newCodeVerifier() -> String {
        randomToken(32)
    }

    /// The S256 challenge of a verifier: the Base64 URL encoding, without padding, of its SHA-256.
    public static func codeChallenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// `count` bytes from the system's secure random source, as Base64 URL without padding.
    static func randomToken(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }

        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static let verifierPattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9\\-._~]{43,128}\\z")

    static func isValidVerifier(_ verifier: String) -> Bool {
        verifierPattern.firstMatch(in: verifier, range: NSRange(verifier.startIndex..., in: verifier)) != nil
    }

    // MARK: Authorization request and redirect

    /// Builds the authorization request with S256 PKCE and a state. It sends nothing. The authorization endpoint is the production page
    /// unless the configuration names another (``OAuthConfig/withMetadata(_:)``). No `scopes` leaves `scope` out, which the server reads as
    /// the read scopes only (`read:account`, `read:trading`). Leave `state` out for a random one (the better choice). `resource` (RFC 8707) is
    /// the API address, which the server accepts with or without the trailing slash (`https://api.traderspost.io`), so leave it out unless a server asks.
    public func newAuthorizationRequest(redirectURI: String, scopes: [Scope] = [], state: String? = nil, resource: String? = nil) throws -> AuthorizationRequest {
        guard !config.clientID.isEmpty else {
            throw TradersPostError(kind: .invalidArgument, message: "An authorization request needs the clientID of the app.")
        }

        guard !redirectURI.isEmpty else {
            throw TradersPostError(kind: .invalidArgument, message: "An authorization request needs a redirectURI.")
        }

        var endpoint = Self.nonEmpty(config.authorizationEndpoint)

        if endpoint == nil {
            guard base == TradersPostClient.defaultBaseURL.absoluteString else {
                throw TradersPostError(kind: .invalidArgument, message: "Another server than \(TradersPostClient.defaultBaseURL.absoluteString) says where its sign-in page is: use discover() and OAuthConfig.withMetadata(_:).")
            }

            endpoint = Self.defaultAuthorizationURL
        }

        guard Self.isSecureAddress(endpoint!) else {
            throw TradersPostError(kind: .invalidArgument, message: "The authorization endpoint must be an https address with no user information (http only for localhost, 127.0.0.1 and [::1]).")
        }

        let verifier = Self.newCodeVerifier()
        let chosenState = Self.nonEmpty(state) ?? Self.randomToken(24)

        var query: [(String, String)] = [
            ("client_id", config.clientID),
            ("code_challenge", Self.codeChallenge(verifier)),
            ("code_challenge_method", "S256"),
            ("redirect_uri", redirectURI),
            ("response_type", "code"),
            ("state", chosenState),
        ]

        if !scopes.isEmpty { query.append(("scope", Scope.join(scopes))) }
        if let resource, !resource.isEmpty { query.append(("resource", resource)) }

        let address = endpoint! + (endpoint!.contains("?") ? "&" : "?") + Self.formEncode(query.sorted { $0.0 < $1.0 })

        guard let url = URL(string: address) else {
            throw TradersPostError(kind: .invalidArgument, message: "The authorization endpoint is not an address.")
        }

        return AuthorizationRequest(url: url, state: chosenState, codeVerifier: verifier)
    }

    /// Reads the `callbackURL` the person came back to and returns the authorization code. It refuses, with an ``OAuthError`` and before anything
    /// else, a redirect whose state is not the one of the request (`stateMismatch`) or whose `iss` is not the issuer of the authorization
    /// server (`issuerMismatch`, RFC 9207); then it returns the server's own refusal (`access_denied` when the person said no) or, when
    /// there is none, the code. A `state`, `iss` or `code` given more than once is refused as that failure (a repeated `error` is read as
    /// its first value). `issuer` is the `issuer` of ``discover()``. The code works once.
    public static func parseCallback(_ callbackURL: String, state: String, issuer: String) throws -> String {
        guard !state.isEmpty, !issuer.isEmpty else {
            throw TradersPostError(kind: .invalidArgument, message: "parseCallback needs the state of the request and the issuer of the server.")
        }

        guard let parts = URLComponents(string: callbackURL), let scheme = parts.scheme, !scheme.isEmpty else {
            throw TradersPostError(kind: .invalidArgument, message: "The redirect is not an absolute address.")
        }

        // Every value of a parameter, in order: a parameter that is given twice is ambiguous, and which one wins is not for a redirect to say.
        func values(_ name: String) -> [String] {
            (parts.percentEncodedQueryItems ?? []).compactMap { item in
                item.name.replacingOccurrences(of: "+", with: " ").removingPercentEncoding == name
                    // A form value: `+` is a space, which URLComponents does not do.
                    ? (item.value ?? "").replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" : nil
            }
        }

        func value(_ name: String) -> String {
            values(name).first ?? ""
        }

        let states = values("state"), issuers = values("iss")

        // Both are compared in full, whatever the first difference.
        let sameState = states.count == 1 && constantTimeEquals(states[0], state)
        let sameIssuer = issuers.count == 1 && constantTimeEquals(issuers[0], issuer)

        guard sameState else {
            throw OAuthError(code: OAuthError.stateMismatch, description: "The redirect does not belong to the sign-in that was started, so it was ignored.")
        }

        guard sameIssuer else {
            throw OAuthError(code: OAuthError.issuerMismatch, description: "The redirect came from another authorization server than \(issuer).")
        }

        let failure = value("error")

        if !failure.isEmpty {
            throw OAuthError(code: failure, description: value("error_description"))
        }

        let codes = values("code")

        guard codes.count == 1, !codes[0].isEmpty else {
            throw OAuthError(code: OAuthError.missingCode, description: codes.count > 1 ? "The redirect carries more than one code." : "The redirect carries no code.")
        }

        return codes[0]
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var difference = x.count ^ y.count

        for i in 0..<max(x.count, y.count) {
            difference |= Int(i < x.count ? x[i] : 0) ^ Int(i < y.count ? y[i] : 0)
        }

        return difference == 0
    }

    // MARK: Tokens

    /// Trades the code for tokens. A code works once: using it again is an `invalid_grant` that also revokes what it issued.
    /// `redirectURI` is the one of the authorization request, exactly; `codeVerifier` is the one of the ``AuthorizationRequest``.
    /// After a cancellation, a timeout, a connection error or an answer that cannot be used, count the code as spent.
    public func exchange(code: String, redirectURI: String, codeVerifier: String, resource: String? = nil) async throws -> TokenSet {
        guard !code.isEmpty, !redirectURI.isEmpty else {
            throw TradersPostError(kind: .invalidArgument, message: "An exchange needs the code and the redirect URI.")
        }

        guard Self.isValidVerifier(codeVerifier) else {
            throw TradersPostError(kind: .invalidArgument, message: "The code verifier must be 43 to 128 characters of A-Z a-z 0-9 - . _ ~")
        }

        var form = [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI), ("code_verifier", codeVerifier)]

        if let resource, !resource.isEmpty { form.append(("resource", resource)) }

        return try await token(form, previousRefresh: "")
    }

    /// Renews the access token. The refresh token rotates: store the one in the result. A server that answers none keeps the old one
    /// valid, so the result carries it. `scopes` asks for fewer scopes than the grant has; a scope the grant never had is an `invalid_scope`.
    /// After a cancellation, a timeout, a connection error or an answer that cannot be used, count the refresh token as spent.
    public func refresh(refreshToken: String, scopes: [Scope] = [], resource: String? = nil) async throws -> TokenSet {
        guard !refreshToken.isEmpty else {
            throw TradersPostError(kind: .invalidArgument, message: "A refresh needs the refresh token.")
        }

        var form = [("grant_type", "refresh_token"), ("refresh_token", refreshToken)]

        if !scopes.isEmpty { form.append(("scope", Scope.join(scopes))) }
        if let resource, !resource.isEmpty { form.append(("resource", resource)) }

        return try await token(form, previousRefresh: refreshToken)
    }

    /// What to call an issuer that is not `base`, without quoting the answer: only the slash that is all that differs is said.
    private static func otherIssuer(_ issuer: String, than base: String) -> String {
        if issuer.isEmpty { return "no issuer" }

        return issuer == base + "/" ? base + "/" : "another issuer"
    }

    /// The most seconds an `expires_in` or a `Retry-After` is believed: ten years. The code is spent when the answer arrives, so a field of
    /// no use must never lose the tokens.
    static let maxSeconds: TimeInterval = 315_360_000

    /// Only `access_token` is required. The other fields of the wrong JSON type, or null, are absent; `expires_in` is a number or a
    /// numeric string.
    private struct TokenAnswer: Decodable {
        let accessToken: String?
        let tokenType: String?
        let expiresIn: Double?
        let refreshToken: String?
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
            case scope
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            accessToken = try? c.decode(String.self, forKey: .accessToken)
            tokenType = try? c.decode(String.self, forKey: .tokenType)
            refreshToken = try? c.decode(String.self, forKey: .refreshToken)
            scope = try? c.decode(String.self, forKey: .scope)

            if let number = try? c.decode(Double.self, forKey: .expiresIn) {
                expiresIn = number
            } else if let text = try? c.decode(String.self, forKey: .expiresIn) {
                expiresIn = Double(text.trimmingCharacters(in: .whitespaces))
            } else {
                expiresIn = nil
            }
        }
    }

    private func token(_ fields: [(String, String)], previousRefresh: String) async throws -> TokenSet {
        var form = fields
        var request = try makeRequest(Self.nonEmpty(config.tokenEndpoint) ?? base + "/oauth/token", method: "POST")
        let secret = config.clientSecret ?? ""

        switch clientAuth {
        case .clientSecretBasic:
            // The id and secret are in the Basic header, and Basic and a secret in the body are never both.
            let credentials = Self.formEscape(config.clientID, space: "+") + ":" + Self.formEscape(secret, space: "+")
            request.setValue("Basic " + Data(credentials.utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        case .clientSecretPost:
            form.append(("client_id", config.clientID))
            form.append(("client_secret", secret))
        case .none:
            form.append(("client_id", config.clientID))
        }

        request.httpBody = Data(Self.formEncode(form.sorted { $0.0 < $1.0 }).utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let answer: TokenAnswer = try await send(request)

        guard let access = answer.accessToken, !access.isEmpty else {
            throw OAuthError(code: OAuthError.badResponse, description: "The token answer has no access_token.", status: 200)
        }

        if let type = answer.tokenType, !type.isEmpty, type.lowercased() != "bearer" {
            throw OAuthError(code: OAuthError.badResponse, description: "The token answer is not of type bearer: the SDK handles bearer tokens only.", status: 200)
        }

        let refreshToken = Self.nonEmpty(answer.refreshToken) ?? previousRefresh
        var expiresAt: Date?

        // A number of seconds of 0 or less is a token that has already expired; only an absent or unreadable one means "no expiry".
        if let seconds = answer.expiresIn, !seconds.isNaN {
            expiresAt = Date().addingTimeInterval(seconds > 0 ? min(seconds, Self.maxSeconds) : 0)
        }

        return TokenSet(accessToken: access, tokenType: Self.nonEmpty(answer.tokenType) ?? "Bearer", refreshToken: refreshToken, scopes: Scope.split(answer.scope ?? ""), expiresAt: expiresAt)
    }

    // MARK: Wire

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }

        return value
    }

    /// `application/x-www-form-urlencoded` of pairs.
    static func formEncode(_ pairs: [(String, String)]) -> String {
        pairs.map { formEscape($0.0) + "=" + formEscape($0.1) }.joined(separator: "&")
    }

    /// The unreserved characters stay and the rest is percent-encoded, a space as `space`: `%20` for a query (read as a space by a form
    /// parser and by a URL parser alike), `+` for the Basic credentials (RFC 6749 section 2.3.1: form-urlencoded).
    static func formEscape(_ text: String, space: String = "%20") -> String {
        var out = ""

        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "~"):
                out.unicodeScalars.append(Unicode.Scalar(byte))
            case UInt8(ascii: " "):
                out += space
            default:
                out += String(format: "%%%02X", byte)
            }
        }

        return out
    }

    private func makeRequest(_ address: String, method: String) throws -> URLRequest {
        guard Self.isSecureAddress(address), let url = URL(string: address) else {
            throw TradersPostError(kind: .invalidArgument, message: "The OAuth endpoint \(Self.describe(address)) is not an https address with no user information, space, control character or backslash (http only for localhost, 127.0.0.1 and [::1]).")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        #if canImport(FoundationNetworking)
        // Foundation on Linux cuts the timeout to whole seconds: 0.5 would become 0 and every call would time out at once.
        request.timeoutInterval = max(1, config.timeout.rounded(.up))
        #else
        request.timeoutInterval = config.timeout
        #endif
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // As the client's requests: Foundation leaves a body compressed when `Content-Encoding` is a list.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("traderspost-swift/\(tradersPostSDKVersion)", forHTTPHeaderField: "User-Agent")

        return request
    }

    private func getJSON<T: Decodable>(_ address: String) async throws -> T {
        try await send(makeRequest(address, method: "GET"))
    }

    /// OAuth endpoint answers are small, and a larger one is not one of theirs: reading stops there, with a bad response.
    static let bodyLimit = 1 << 20

    /// Sends the request without a bearer token, follows no redirect, and reads an answer of 2xx as JSON and any other as an ``OAuthError``.
    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let host = request.url?.host ?? ""
        let (body, response) = try await transport.send(request, timeout: config.timeout, limit: Self.bodyLimit)

        if response.statusCode >= 300 || response.statusCode < 200 {
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TradersPostError.seconds)
            let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")

            if let refusal = try? JSONDecoder().decode(Refusal.self, from: body), let code = refusal.error, !code.isEmpty {
                throw OAuthError(code: code, description: refusal.errorDescription ?? "", status: response.statusCode, retryAfter: retryAfter, challenge: challenge)
            }

            // RFC 6749 section 5.2: a 401 that names the scheme to authenticate with is `invalid_client`. Foundation on Linux does not
            // give the body of such an answer.
            if body.isEmpty, response.statusCode == 401, challenge != nil {
                throw OAuthError(code: "invalid_client", description: "Client authentication failed.", status: 401, retryAfter: retryAfter, challenge: challenge)
            }

            throw OAuthError(code: OAuthError.badResponse, description: "\(host) answered \(response.statusCode) with no OAuth error.", status: response.statusCode, retryAfter: retryAfter, challenge: challenge)
        }

        do {
            return try JSONDecoder().decode(T.self, from: body)
        } catch {
            throw OAuthError(code: OAuthError.badResponse, description: "The answer of \(host) is not the JSON that was expected.", status: response.statusCode)
        }
    }
}

/// The `error` and `error_description` of a refusal (RFC 6749 section 5.2).
private struct Refusal: Decodable {
    let error: String?
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

/// Refuses every redirect, so a request that carries a secret is never repeated at another address, and keeps the answer of a 401 that
/// carried a `WWW-Authenticate` challenge.
private final class RequestGuard: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let trust: TrustedCertificates?
    private let lock = NSLock()
    private var challenge: HTTPURLResponse?

    init(_ trust: TrustedCertificates?) {
        self.trust = trust
    }

    /// The 401 that asked for credentials, when there was one.
    var challenged: HTTPURLResponse? {
        lock.lock()
        defer { lock.unlock() }

        return challenge
    }

    #if canImport(FoundationNetworking)
    // Foundation on Linux has no `URLSession.bytes(for:)`: the answer is collected here as it arrives, and the task is cancelled at the
    // size limit or the deadline, which is the same as stopping to read.
    private var limit = 0
    private var deadline: UInt64 = 0
    private var collected = Data()
    private var answer: HTTPURLResponse?
    private var overflowed = false
    private var late = false
    private var shared = false
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?

    /// What stops a task, for one that is not yet started. A task of the caller's session (`shared`) tells this delegate of its data too.
    func bound(limit: Int, deadline: UInt64, shared: Bool = false) {
        self.limit = limit
        self.deadline = deadline
        self.shared = shared
    }

    /// The deadline passed with no data to notice it by.
    func expire() {
        lock.lock()
        late = true
        lock.unlock()
    }

    /// Why the guard cancelled the task, when it did.
    func stopped(_ host: String) -> (any Error)? {
        lock.lock()
        defer { lock.unlock() }

        if overflowed {
            return OAuthError(code: OAuthError.badResponse, description: "The answer of \(host) is larger than \(limit) bytes.", status: answer?.statusCode ?? 0)
        }

        return late ? TradersPostError(kind: .timeout, message: "The OAuth request to \(host) did not finish in time.") : nil
    }

    /// What a task that did not end well had received all the same: whole tokens, or the whole of a refusal.
    var whole: (Data, HTTPURLResponse)? {
        lock.lock()
        defer { lock.unlock() }

        guard !overflowed, let answer, OAuthTransport.isWhole(collected, of: answer) || OAuthTransport.isRefusal(collected, of: answer) else { return nil }

        return (collected, answer)
    }

    /// Runs the request on `session`, whose delegate this is.
    func run(_ session: URLSession, _ request: URLRequest, limit: Int, deadline: UInt64) async throws -> (Data, HTTPURLResponse) {
        bound(limit: limit, deadline: deadline)
        let task = session.dataTask(with: request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<(Data, HTTPURLResponse), any Error>) in
                lock.lock()
                continuation = waiting
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        answer = response as? HTTPURLResponse

        if response.expectedContentLength > Int64(limit) {
            overflowed = true
            lock.unlock()
            completionHandler(.cancel)

            return
        }

        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        collected.append(data)
        let stop: Bool

        if collected.count > limit {
            overflowed = true
            stop = true
        } else if DispatchTime.now().uptimeNanoseconds > deadline {
            late = true
            stop = true
        } else {
            // Foundation never ends a task of the caller's session that a `Basic` challenge answers, and asks no delegate about it: the
            // refusal is all here, so the task is ended.
            stop = shared && OAuthTransport.isRefusal(collected, of: answer)
        }

        lock.unlock()

        if stop { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let why = stopped(task.originalRequest?.url?.host ?? "") {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(throwing: why)

            return
        }

        lock.lock()
        let waiting = continuation
        continuation = nil
        let outcome: Result<(Data, HTTPURLResponse), any Error>

        if let error, (error as? URLError)?.code == .cancelled || !OAuthTransport.isWhole(collected, of: answer) {
            outcome = .failure(error)
        } else if let answer {
            outcome = .success((collected, answer))
        } else {
            outcome = .failure(TradersPostError(kind: .connection, message: "The OAuth request failed: the answer is not HTTP."))
        }

        lock.unlock()
        waiting?.resume(with: outcome)
    }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// A `WWW-Authenticate` challenge on a 401 is an answer to read (`invalid_client`), not a login to attempt: the credentials are the
    /// app's own, sent with the request.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if canImport(Security)
        if let trust, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            let (disposition, credential) = trust.disposition(for: challenge)
            completionHandler(disposition, credential)

            return
        }
        #endif

        lock.lock()
        self.challenge = challenge.failureResponse as? HTTPURLResponse
        lock.unlock()

        #if canImport(FoundationNetworking)
        // Foundation on Linux never delivers the answer to a challenge it was not given credentials for: it hangs, or fails with `cancelled`.
        // The answer is the one kept above, without its body.
        completionHandler(.cancelAuthenticationChallenge, nil)
        #else
        completionHandler(.performDefaultHandling, nil)
        #endif
    }
}

/// Runs the requests of the OAuth helpers on the session of the caller, or, when there is none, each on a session of its own that
/// refuses redirects (Foundation on Linux ignores the delegate of a single task, so the guard is the delegate of the session). A
/// session of the caller is theirs to configure: what it does with a redirect it does, and an answer that is still a 3xx is a bad response.
private final class OAuthTransport: Sendable {
    private let session: URLSession?
    private let trustedCertificates: TrustedCertificates?

    init(session: URLSession?, trustedCertificates: TrustedCertificates?) {
        self.session = session
        self.trustedCertificates = trustedCertificates
    }

    /// Whether the whole of a JSON object has arrived with a 2xx status: the connection may break after it, and the tokens in it are
    /// valid. An object that was cut anywhere does not parse.
    static func isWhole(_ data: Data, of response: HTTPURLResponse?) -> Bool {
        guard let response, (200..<300).contains(response.statusCode) else { return false }

        return foreignJSON(data) is [String: Any]
    }

    /// Whether the whole of a JSON object has arrived with a 401 or a 407.
    static func isRefusal(_ data: Data, of response: HTTPURLResponse?) -> Bool {
        guard let response, [401, 407].contains(response.statusCode) else { return false }

        return foreignJSON(data) is [String: Any]
    }

    #if canImport(FoundationNetworking)
    /// The answer of `request` on a session of the caller, within `deadline`: Foundation there never ends some tasks (a `Basic`
    /// challenge), and the timeouts of the session are the caller's, so the task is cancelled when the time is up.
    private static func data(for request: URLRequest, on session: URLSession, guard refusal: RequestGuard, deadline: UInt64) async throws -> (Data, URLResponse) {
        let exchange = Task { try await session.data(for: request, delegate: refusal) }
        let now = DispatchTime.now().uptimeNanoseconds
        let timer = Task {
            try await Task.sleep(nanoseconds: deadline > now ? deadline - now : 0)
            refusal.expire()
            exchange.cancel()
        }
        defer { timer.cancel() }

        return try await withTaskCancellationHandler {
            try await exchange.value
        } onCancel: {
            exchange.cancel()
        }
    }
    #endif

    /// What `call` answers. A failure that is not the system's may hold anything a client of the caller put in it: only its class is said.
    private static func answer<Value>(of host: String, _ call: () async throws -> Value) async throws -> Value {
        do {
            return try await call()
        } catch let error where !(error is URLError || error is CancellationError) {
            let raised = error as NSError

            throw TradersPostError(kind: .connection, message: "The OAuth request to \(host) failed: the HTTP client failed with \(raised.domain) (code \(raised.code))")
        }
    }

    /// Reads the answer as it arrives and stops at `limit` bytes with a bad response, or at `timeout` seconds in all with a timeout
    /// error: a server that drips its body cannot keep the call for longer than that.
    func send(_ request: URLRequest, timeout: TimeInterval, limit: Int) async throws -> (Data, HTTPURLResponse) {
        let host = request.url?.host ?? ""
        let refusal = RequestGuard(trustedCertificates)
        // A monotonic clock, so a change of the wall clock cannot extend or cut it.
        let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(min(timeout, 1e6) * 1e9)
        let used: URLSession

        if let session {
            used = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForResource = max(1, timeout.rounded(.up))
            used = URLSession(configuration: configuration, delegate: refusal, delegateQueue: nil)
        }

        defer {
            if session == nil { used.finishTasksAndInvalidate() }
        }

        #if !canImport(FoundationNetworking)
        var data = Data()
        var begun: HTTPURLResponse?
        #endif

        do {
            #if canImport(FoundationNetworking)
            // Foundation on Linux has no `bytes(for:)`. Without a session of the caller, the answer is collected by the delegate of
            // the session, which stops at the limit and the deadline. On a session of the caller the same delegate is that of the one
            // task: Foundation there tells it of the data, so the same limit and deadline stop it.
            if session == nil {
                return try await refusal.run(used, request, limit: limit, deadline: deadline)
            }

            refusal.bound(limit: limit, deadline: deadline, shared: true)
            let whole: Data
            let response: URLResponse

            do {
                (whole, response) = try await Self.answer(of: host) { try await Self.data(for: request, on: used, guard: refusal, deadline: deadline) }
            } catch {
                // Whole tokens before the task failed: the old refresh token is spent, so they are taken. A whole refusal says why.
                if !Task.isCancelled, let kept = refusal.whole { return kept }
                if let why = refusal.stopped(host) { throw why }

                throw error
            }

            guard let http = response as? HTTPURLResponse else {
                throw TradersPostError(kind: .connection, message: "The OAuth request to \(host) failed: the answer is not HTTP.")
            }

            if whole.count > limit {
                throw OAuthError(code: OAuthError.badResponse, description: "The answer of \(host) is larger than \(limit) bytes.", status: http.statusCode)
            }

            return (whole, http)
            #else
            let own = session
            let (stream, response) = try await Self.answer(of: host) { try await used.bytes(for: request, delegate: own == nil ? nil : refusal) }

            guard let http = response as? HTTPURLResponse else {
                throw TradersPostError(kind: .connection, message: "The OAuth request to \(host) failed: the answer is not HTTP.")
            }

            if response.expectedContentLength > Int64(limit) {
                throw OAuthError(code: OAuthError.badResponse, description: "The answer of \(host) is larger than \(limit) bytes.", status: http.statusCode)
            }

            begun = http

            for try await byte in stream {
                if DispatchTime.now().uptimeNanoseconds > deadline {
                    throw TradersPostError(kind: .timeout, message: "The OAuth request to \(host) did not finish in \(timeout) seconds.")
                }

                data.append(byte)

                if data.count > limit {
                    throw OAuthError(code: OAuthError.badResponse, description: "The answer of \(host) is larger than \(limit) bytes.", status: http.statusCode)
                }
            }

            return (data, http)
            #endif
        } catch let error as URLError {
            #if !canImport(FoundationNetworking)
            if !Task.isCancelled, let begun, Self.isWhole(data, of: begun) { return (data, begun) }
            #endif
            if error.code == .cancelled, !Task.isCancelled, let challenged = refusal.challenged { return (Data(), challenged) }
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }

            throw TradersPostError(
                kind: error.code == .timedOut ? .timeout : .connection,
                message: "The OAuth request to \(host) failed: \(error.localizedDescription)",
                underlying: error
            )
        }
    }
}
