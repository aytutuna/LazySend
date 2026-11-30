import Foundation

public enum LinkProtocol {
    public static let version = 1
    public static let defaultPort = 52734
    public static let serviceType = "_lazysend._tcp"
    public static let txtIdKey = "id"
    public static let txtNameKey = "n"
    public static let maxTxtNameBytes = 64
    public static let chunkBytes = 8 * 1024 * 1024
    public static let galleryBatch = 1000
    public static let maxOutboxWait = 25
    /// An outbox item queued longer ago than this (seconds) is listed without its clip flag.
    public static let clipMaxAge: TimeInterval = 300
    public static let maxTextBytes = 1024 * 1024
    public static let maxAddresses = 8
    public static let serviceName = "lazysend"
}

public struct PairRequest: Codable, Equatable {
    public var token: String
    public var phoneId: String
    public var phoneName: String
    public var platform: String
    public var appVersion: String

    public init(token: String, phoneId: String, phoneName: String, platform: String = "ios", appVersion: String) {
        self.token = token
        self.phoneId = phoneId
        self.phoneName = phoneName
        self.platform = platform
        self.appVersion = appVersion
    }
}

public struct ItemRequest: Codable, Equatable {
    public var kind: String
    public var text: String?
    public var url: String?
    public var name: String?
    public var size: Int64?
    public var mime: String?
    public var modified: String?
    public var sourceId: String?
    public var sha256: String?
    public var sendId: String?
    public var clip: Bool?

    public init(kind: String, text: String? = nil, url: String? = nil, name: String? = nil, size: Int64? = nil,
                mime: String? = nil, modified: String? = nil, sourceId: String? = nil, sha256: String? = nil, sendId: String? = nil,
                clip: Bool? = nil) {
        self.kind = kind
        self.text = text
        self.url = url
        self.name = name
        self.size = size
        self.mime = mime
        self.modified = modified
        self.sourceId = sourceId
        self.sha256 = sha256
        self.sendId = sendId
        self.clip = clip
    }
}

/// Why a request to the computer failed: its error answer (the codes are the stable ones),
/// or a connection that did not work.
public enum LinkError: Error, LocalizedError, Equatable {
    case refused(status: Int, code: String, message: String, offset: Int64?)
    case network(String)
    case wrongCertificate
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .refused(_, _, let message, _): return message
        case .network(let reason): return reason
        case .wrongCertificate: return "The computer's certificate is not the one in the pairing code."
        case .badResponse: return "The computer sent an answer this app cannot read."
        }
    }

    public var status: Int? {
        if case .refused(let status, _, _, _) = self { return status }
        return nil
    }

    public var code: String? {
        if case .refused(_, let code, _, _) = self { return code }
        return nil
    }

    public var offset: Int64? {
        if case .refused(_, _, _, let offset) = self { return offset }
        return nil
    }

    /// The computer asked for a pause (rate limit) or is still finishing the last request for this file.
    public var isBusy: Bool {
        if case .refused(let status, let code, _, _) = self { return status == 429 || code == "busy" || code == "rateLimited" }
        return false
    }

    /// Worth trying again after a wait: no connection, or the computer asked for a pause.
    public var isTransient: Bool {
        if case .network = self { return true }
        return isBusy
    }
}
