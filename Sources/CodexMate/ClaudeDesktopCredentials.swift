import CommonCrypto
import Foundation

/// Reads Desktop's encrypted cache without changing its credentials or refreshing its tokens.
enum ClaudeDesktopCredentialsStore {
    private struct Configuration: Decodable {
        let accountUUID: String?
        let tokenCache: String?

        enum CodingKeys: String, CodingKey {
            case accountUUID = "lastKnownAccountUuid"
            case tokenCache = "oauth:tokenCacheV2"
        }
    }

    static func loadCredentials() throws -> ClaudeOAuthCredentials {
        let fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/config.json")
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ClaudeUsageError.credentialsNotFound
        }
        let configuration = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: fileURL))
        guard let accountUUID = configuration.accountUUID,
              let tokenCache = configuration.tokenCache else {
            throw ClaudeUsageError.credentialsNotFound
        }
        guard let encrypted = Data(base64Encoded: tokenCache) else {
            throw ClaudeUsageError.desktopCredentialsInvalid
        }

        let decrypted = try decrypt(encrypted, password: safeStoragePassword())
        return try ClaudeDesktopCredentialsParser.credentials(from: decrypted, accountUUID: accountUUID)
    }

    private static func safeStoragePassword() throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "Claude Safe Storage", "-w"]
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        var output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ClaudeUsageError.keychainReadFailed(process.terminationStatus)
        }
        if output.last == 10 {
            output.removeLast()
        }
        return output
    }

    // Electron safeStorage on macOS uses a v10 prefix and AES-128-CBC with this PBKDF2 key.
    static func decrypt(_ encrypted: Data, password: Data) throws -> Data {
        guard encrypted.starts(with: Data("v10".utf8)),
              encrypted.count > 3,
              (encrypted.count - 3).isMultiple(of: kCCBlockSizeAES128) else {
            throw ClaudeUsageError.desktopCredentialsInvalid
        }
        let salt = Array("saltysalt".utf8)
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let keyStatus = password.withUnsafeBytes { passwordBytes in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
                password.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                1003, &key, key.count
            )
        }
        guard keyStatus == kCCSuccess else {
            throw ClaudeUsageError.decryptionFailed(keyStatus)
        }

        let ciphertext = Data(encrypted.dropFirst(3))
        let iv = [UInt8](repeating: 32, count: kCCBlockSizeAES128)
        var plaintext = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        let capacity = plaintext.count
        var count = 0
        let status = ciphertext.withUnsafeBytes { ciphertextBytes in
            CCCrypt(
                CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                key, key.count, iv, ciphertextBytes.baseAddress, ciphertext.count,
                &plaintext, capacity, &count
            )
        }
        guard status == kCCSuccess else {
            throw ClaudeUsageError.decryptionFailed(status)
        }
        return Data(plaintext.prefix(count))
    }
}

enum ClaudeDesktopCredentialsParser {
    private struct Entry: Decodable {
        let token: String
        let expiresAt: Double
    }

    private static let desktopClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private static let resourceMarker = ":https://api.anthropic.com:"
    private static let generalScopes: Set<String> = ["user:inference", "user:file_upload", "user:profile"]
    private static let requiredScopes: Set<String> = ["user:inference", "user:profile"]

    /// Newer Desktop builds may cache only tokens with extra scopes (such as `user:sessions:claude_code`),
    /// so any Desktop token that can read the profile qualifies. A live token wins over an expired one,
    /// then the general-scope token, then the one that expires last.
    static func credentials(from data: Data, accountUUID: String, now: Date = Date()) throws -> ClaudeOAuthCredentials {
        let entries = try JSONDecoder().decode([String: Entry?].self, from: data)
        let prefix = "acct:\(accountUUID)|\(desktopClientID):"

        let candidates = entries.compactMap { key, entry -> (credentials: ClaudeOAuthCredentials, isGeneral: Bool)? in
            guard key.hasPrefix(prefix),
                  let entry,
                  !entry.token.isEmpty,
                  let markerRange = key.range(of: resourceMarker) else {
                return nil
            }
            let scopes = Set(key[markerRange.upperBound...].split(separator: " ").map(String.init))
            guard requiredScopes.isSubset(of: scopes) else {
                return nil
            }
            let credentials = ClaudeOAuthCredentials(
                accessToken: entry.token,
                expiresAt: Date(timeIntervalSince1970: entry.expiresAt / 1000)
            )
            return (credentials, scopes == generalScopes)
        }

        let best = candidates.max { lhs, rhs in
            let lhsLive = !lhs.credentials.isExpired(at: now)
            let rhsLive = !rhs.credentials.isExpired(at: now)
            if lhsLive != rhsLive { return rhsLive }
            if lhs.isGeneral != rhs.isGeneral { return rhs.isGeneral }
            return (lhs.credentials.expiresAt ?? .distantPast) < (rhs.credentials.expiresAt ?? .distantPast)
        }
        guard let best else {
            throw ClaudeUsageError.credentialsNotFound
        }
        return best.credentials
    }
}
