import Foundation
import CommonCrypto
import Security
import SQLite3

/// Tier 2: call /api/organizations/<org>/usage ourselves using Claude Desktop's
/// session cookies, for when the local disk cache is stale (e.g. a shared-account
/// partner is active). Port of the Python cookie-decrypt + API path.
///
/// Steps:
///   1. Derive the Chromium "Safe Storage" AES key (Keychain → PBKDF2-HMAC-SHA1).
///      Cached on disk (~/.claude_token_ring_ssk) to avoid repeat Keychain prompts.
///   2. Read + decrypt claude.ai cookies from the Cookies SQLite DB.
///   3. GET the usage endpoint with URLSession.
///
/// Note: the Python version used curl_cffi to mimic Chrome's TLS fingerprint
/// (Cloudflare blocks default Python TLS). URLSession uses Apple's TLS stack;
/// if Cloudflare rejects it (403) we degrade cleanly to Tiers 1+3.
final class ApiUsageSource {
    private var safeStorageKey: Data?
    private var cookiesCache: [String: String]?
    private var cookiesCacheMtime: Double = 0

    private weak var cacheSource: CacheUsageSource?

    init(cacheSource: CacheUsageSource) {
        self.cacheSource = cacheSource
    }

    func fetch() -> UsageSnapshot? {
        guard let org = cacheSource?.orgUUID() else { return nil }
        guard let cookies = readSessionCookies(), cookies["sessionKey"] != nil else { return nil }

        let urlStr = "https://claude.ai/api/organizations/\(org)/usage"
        guard let url = URL(string: urlStr) else { return nil }

        var req = URLRequest(url: url, timeoutInterval: 10)
        let cookieHeader = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                     + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        var result: UsageSnapshot?
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, response, _ in
            defer { sem.signal() }
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode != 200 {
                log("[api] status \(http.statusCode) — degrading to cache/heuristic")
                return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            result = shapeUsage(obj, cacheMtime: Date().timeIntervalSince1970, source: "api")
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return result
    }

    // MARK: - Safe Storage key

    private func getSafeStorageKey() -> Data? {
        if let k = safeStorageKey { return k }

        // Disk cache survives process restarts (no Keychain prompt).
        if let cached = try? Data(contentsOf: URL(fileURLWithPath: Paths.sskCache)),
           cached.count == 16 {
            log("[keychain] disk cache hit — no prompt needed")
            safeStorageKey = cached
            return cached
        }

        log("[keychain] reading Safe Storage password — macOS prompt may appear")
        guard let pw = keychainPassword() else {
            log("[keychain] FAILED to read password")
            return nil
        }
        guard let key = pbkdf2SHA1(password: pw, salt: "saltysalt", rounds: 1003, keyLen: 16) else {
            return nil
        }
        safeStorageKey = key
        // Persist (0600) so future restarts skip the prompt.
        let url = URL(fileURLWithPath: Paths.sskCache)
        try? key.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.sskCache)
        log("[keychain] SUCCESS — key derived and cached")
        return key
    }

    private func keychainPassword() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Constants.keychainService,
            kSecAttrAccount as String: Constants.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return data
    }

    private func pbkdf2SHA1(password: Data, salt: String, rounds: Int, keyLen: Int) -> Data? {
        var derived = Data(count: keyLen)
        let saltData = Data(salt.utf8)
        let status = derived.withUnsafeMutableBytes { (derivedRaw: UnsafeMutableRawBufferPointer) -> Int32 in
            saltData.withUnsafeBytes { (saltRaw: UnsafeRawBufferPointer) -> Int32 in
                password.withUnsafeBytes { (pwRaw: UnsafeRawBufferPointer) -> Int32 in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwRaw.bindMemory(to: Int8.self).baseAddress, password.count,
                        saltRaw.bindMemory(to: UInt8.self).baseAddress, saltData.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        UInt32(rounds),
                        derivedRaw.bindMemory(to: UInt8.self).baseAddress, keyLen
                    )
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    // MARK: - Cookies

    private func readSessionCookies() -> [String: String]? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: Paths.cookiesDB),
              let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else {
            return nil
        }
        if let cached = cookiesCache, mtime == cookiesCacheMtime { return cached }
        guard let key = getSafeStorageKey() else { return nil }

        // Copy the DB so we don't lock Claude's live file.
        let snap = "/tmp/claude_cookies_snap.db"
        try? FileManager.default.removeItem(atPath: snap)
        guard (try? FileManager.default.copyItem(atPath: Paths.cookiesDB, toPath: snap)) != nil else {
            return nil
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(snap, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db); return nil
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = "SELECT name, encrypted_value FROM cookies WHERE host_key LIKE '%claude.ai%'"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        var out: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let namePtr = sqlite3_column_text(stmt, 0) else { continue }
            let name = String(cString: namePtr)
            let blobLen = Int(sqlite3_column_bytes(stmt, 1))
            guard blobLen > 0, let blob = sqlite3_column_blob(stmt, 1) else { continue }
            let enc = Data(bytes: blob, count: blobLen)
            if let value = decryptCookie(enc, key: key) {
                out[name] = value
            }
        }
        cookiesCache = out
        cookiesCacheMtime = mtime
        return out
    }

    /// AES-128-CBC decrypt + strip 32-byte SHA256 host prefix + PKCS7 unpad.
    /// Port of `_decrypt_chrome_cookie`.
    private func decryptCookie(_ encrypted: Data, key: Data) -> String? {
        guard encrypted.count > 3, encrypted.prefix(3) == Data("v10".utf8) else { return nil }
        let ciphertext = encrypted.subdata(in: 3..<encrypted.count)
        let iv = Data(repeating: 0x20, count: 16)  // 16 spaces

        var out = Data(count: ciphertext.count + kCCBlockSizeAES128)
        let outCap = out.count
        var numDecrypted = 0
        let status = out.withUnsafeMutableBytes { (outRaw: UnsafeMutableRawBufferPointer) -> Int32 in
            ciphertext.withUnsafeBytes { (ctRaw: UnsafeRawBufferPointer) -> Int32 in
                iv.withUnsafeBytes { (ivRaw: UnsafeRawBufferPointer) -> Int32 in
                    key.withUnsafeBytes { (keyRaw: UnsafeRawBufferPointer) -> Int32 in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            0,  // no padding option — we unpad PKCS7 manually
                            keyRaw.baseAddress, key.count,
                            ivRaw.baseAddress,
                            ctRaw.baseAddress, ciphertext.count,
                            outRaw.baseAddress, outCap,
                            &numDecrypted
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess, numDecrypted > 0 else { return nil }
        var pt = out.prefix(numDecrypted)

        // PKCS7 unpad.
        guard let pad = pt.last, pad >= 1, pad <= 16, pt.count >= Int(pad) else { return nil }
        pt = pt.prefix(pt.count - Int(pad))

        // macOS Chromium prepends a 32-byte SHA256("host\0<host_key>").
        let bytes = pt.count > 32 ? pt.suffix(from: pt.startIndex + 32) : pt
        return String(decoding: bytes, as: UTF8.self)
    }
}
