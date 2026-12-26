import CryptoKit
import Foundation

public struct SemVer: Equatable, Sendable {
    public let text: String

    /// Strict SemVer 2.0.0 (<= 64 bytes).
    public init(parsing s: String) throws {
        guard s.utf8.count <= 64, !s.isEmpty else { throw AutomationError.invalidManifest }
        var rest = Substring(s)
        var build: Substring?
        if let plus = rest.firstIndex(of: "+") { build = rest[rest.index(after: plus)...]; rest = rest[..<plus] }
        var pre: Substring?
        if let dash = rest.firstIndex(of: "-") { pre = rest[rest.index(after: dash)...]; rest = rest[..<dash] }
        func alnum(_ x: Substring) -> Bool { x.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D } }
        func numeric(_ x: Substring) -> Bool { !x.isEmpty && x.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
        let core = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard core.count == 3, core.allSatisfy({ numeric($0) && $0.count <= 10 && ($0 == "0" || $0.first != "0") }) else { throw AutomationError.invalidManifest }
        if let pre {
            let ids = pre.split(separator: ".", omittingEmptySubsequences: false)
            guard ids.allSatisfy({ !$0.isEmpty && alnum($0) && (!numeric($0) || $0 == "0" || $0.first != "0") }) else { throw AutomationError.invalidManifest }
        }
        if let build {
            let ids = build.split(separator: ".", omittingEmptySubsequences: false)
            guard ids.allSatisfy({ !$0.isEmpty && alnum($0) }) else { throw AutomationError.invalidManifest }
        }
        text = s
    }

    /// SemVer 2.0.0 item 11 precedence. Build metadata is ignored, so this is not `==` (which compares exact text).
    public func comparePrecedence(to other: SemVer) -> ComparisonResult {
        func parts(_ v: SemVer) -> (core: [Substring], pre: [Substring]?) {
            let noBuild = v.text.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let pieces = noBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            return (pieces[0].split(separator: ".", omittingEmptySubsequences: false),
                    pieces.count > 1 ? pieces[1].split(separator: ".", omittingEmptySubsequences: false) : nil)
        }
        func bytewise(_ a: Substring, _ b: Substring) -> ComparisonResult {
            let x = Array(a.utf8), y = Array(b.utf8)
            if x == y { return .orderedSame }
            return x.lexicographicallyPrecedes(y) ? .orderedAscending : .orderedDescending
        }
        // Canonical (no leading zero) ASCII digits: longer is larger, equal length compares bytewise. Never overflows.
        func numeric(_ a: Substring, _ b: Substring) -> ComparisonResult {
            if a.utf8.count != b.utf8.count { return a.utf8.count < b.utf8.count ? .orderedAscending : .orderedDescending }
            return bytewise(a, b)
        }
        func isNumeric(_ x: Substring) -> Bool { x.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
        let l = parts(self), r = parts(other)
        for (a, b) in zip(l.core, r.core) {
            let c = numeric(a, b)
            if c != .orderedSame { return c }
        }
        switch (l.pre, r.pre) {
            case (nil, nil): return .orderedSame
            case (nil, _?): return .orderedDescending
            case (_?, nil): return .orderedAscending
            case let (a?, b?):
                for (x, y) in zip(a, b) {
                    let c: ComparisonResult = switch (isNumeric(x), isNumeric(y)) {
                        case (true, true): numeric(x, y)
                        case (true, false): .orderedAscending
                        case (false, true): .orderedDescending
                        case (false, false): bytewise(x, y)
                    }
                    if c != .orderedSame { return c }
                }
                if a.count == b.count { return .orderedSame }
                return a.count < b.count ? .orderedAscending : .orderedDescending
        }
    }
}

public struct IndexEntry: Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let version: String
    public let packagePath: String
    public let sha256: String
    public let size: Int
    /// Optional display metadata; when present it must equal the fetched manifest's field. Display text only.
    public let author: String?
    public let summary: String?
    public let category: String?

    init(id: UUID, name: String, version: String, packagePath: String, sha256: String, size: Int,
         author: String? = nil, summary: String? = nil, category: String? = nil)
    {
        self.id = id; self.name = name; self.version = version; self.packagePath = packagePath
        self.sha256 = sha256; self.size = size
        self.author = author; self.summary = summary; self.category = category
    }
}

public struct RepositoryIndex: Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let sequence: Int64
    public let issuedAt: Date
    public let expiresAt: Date
    public let plugins: [IndexEntry]
}

public struct PublicKeyFingerprint: Equatable, Hashable, Sendable {
    /// Full lowercase SHA-256 hex of the raw 32-byte key.
    public let hex: String
    public let rawKey: Data

    init?(rawKey: Data) {
        guard rawKey.count == 32 else { return nil }
        self.rawKey = rawKey
        hex = Digest.sha256Hex(rawKey)
    }
}

public enum SignatureStatus: Equatable, Sendable { case unsigned, signed(PublicKeyFingerprint) }

/// A fully validated, immutable view of one fetched envelope. Only `RepositoryEnvelope.verify` (and the
/// store's validated loader) can create one.
public struct VerifiedSnapshot: Equatable, Sendable {
    public let url: RepositoryURL
    public let index: RepositoryIndex
    public let payloadDigest: String
    public let signature: SignatureStatus
    let envelope: Data
}

public enum RepositoryEnvelope {
    static let signatureDomain = Data("InterceptorRepository/v1".utf8) + [0]

    /// Validates sizes, strict JSON, base64, signature (if present), index fields, issuedAt/expiresAt.
    public static func verify(envelope: Data, url: RepositoryURL, now: Date) throws -> VerifiedSnapshot {
        let s = try verifyStructure(envelope: envelope, url: url)
        try checkTime(s.index, now: now)
        return s
    }

    /// Time rules: expired, issued too far ahead, lifetime bounds.
    static func checkTime(_ i: RepositoryIndex, now: Date) throws {
        guard i.expiresAt > now else { throw AutomationError.expired }
        guard i.issuedAt <= now.addingTimeInterval(Limits.clockSkew) else { throw AutomationError.notYetValid }
        let life = i.expiresAt.timeIntervalSince(i.issuedAt)
        guard life > 0 else { throw AutomationError.invalidJSON }
        guard life <= Limits.maxLifetime else { throw AutomationError.lifetimeTooLong }
    }

    /// Everything except wall-clock checks (used when reloading persisted snapshots).
    static func verifyStructure(envelope: Data, url: RepositoryURL) throws -> VerifiedSnapshot {
        guard envelope.count <= Limits.envelope else { throw AutomationError.limitExceeded }
        let top = try JSONFields(StrictJSON.parse(envelope), required: ["schemaVersion", "payload"], optional: ["signature"])
        guard try top.int("schemaVersion") == 1 else { throw AutomationError.invalidJSON }
        let payload = try StrictBase64.decode(top.string("payload"))
        guard payload.count <= Limits.payload else { throw AutomationError.limitExceeded }

        var status = SignatureStatus.unsigned
        if top.has("signature") {
            let sig = try JSONFields(top.value("signature"), required: ["algorithm", "publicKey", "value"], error: .invalidSignature)
            guard try sig.string("algorithm") == "ed25519",
                  let key = try? StrictBase64.decode(try sig.string("publicKey")), key.count == 32,
                  let value = try? StrictBase64.decode(try sig.string("value")), value.count == 64,
                  let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
                  pub.isValidSignature(value, for: signatureDomain + payload),
                  let fp = PublicKeyFingerprint(rawKey: key) else { throw AutomationError.invalidSignature }
            status = .signed(fp)
        }
        let index = try parseIndex(StrictJSON.parse(payload))
        return VerifiedSnapshot(url: url, index: index, payloadDigest: Digest.sha256Hex(payload), signature: status, envelope: envelope)
    }

    private static func parseIndex(_ v: JSONValue) throws -> RepositoryIndex {
        let f = try JSONFields(v, required: ["schemaVersion", "id", "name", "sequence", "issuedAt", "expiresAt", "plugins"])
        guard try f.int("schemaVersion") == 1 else { throw AutomationError.invalidJSON }
        let name = try f.string("name")
        let seq = try f.int("sequence")
        guard Text.isDisplayName(name), (1 ... Limits.maxSequence).contains(seq),
              let issued = try DateCodec.parse(f.string("issuedAt")), let expires = try DateCodec.parse(f.string("expiresAt"))
        else {
            throw AutomationError.invalidJSON
        }
        let raw = try f.array("plugins")
        guard raw.count <= Limits.plugins else { throw AutomationError.limitExceeded }
        var entries = [IndexEntry](), seen = Set<UUID>()
        for p in raw {
            let e = try JSONFields(p, required: ["id", "name", "version", "packagePath", "sha256", "size"], optional: ["author", "summary", "category"])
            let id = try e.uuid("id"), size = try e.int("size")
            let version = try e.string("version"), path = try e.string("packagePath"), sha = try e.string("sha256")
            guard try Text.isDisplayName(e.string("name")), (1 ... Int64(Limits.package)).contains(size),
                  RepositoryURL.isValidRelativePath(path), Digest.isHex64(sha), seen.insert(id).inserted,
                  (try? SemVer(parsing: version)) != nil else { throw AutomationError.invalidJSON }
            var author: String?, summary: String?, category: String?
            if e.has("author") {
                let a = try e.string("author")
                guard Text.isOptionalText(a, maxCharacters: 80, maxBytes: 256) else { throw AutomationError.invalidJSON }
                author = a
            }
            if e.has("summary") {
                let t = try e.string("summary")
                guard Text.isOptionalText(t, maxCharacters: 280, maxBytes: 1024) else { throw AutomationError.invalidJSON }
                summary = t
            }
            if e.has("category") {
                let c = try e.string("category")
                guard Text.isScalarBoundedText(c, maxScalars: 80, maxBytes: 256) else { throw AutomationError.invalidJSON }
                category = c
            }
            try entries.append(IndexEntry(id: id, name: e.string("name"), version: version, packagePath: path, sha256: sha, size: Int(size),
                                          author: author, summary: summary, category: category))
        }
        return try RepositoryIndex(id: f.uuid("id"), name: name, sequence: seq, issuedAt: issued, expiresAt: expires, plugins: entries)
    }
}
