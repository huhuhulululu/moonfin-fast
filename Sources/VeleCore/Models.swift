import Foundation

// MARK: - Constants & Defaults

public let veleClientName = "Vele"
public let veleClientVersion = "1.0.0"
public let veleDeviceIdKey = "vele.deviceId"
public let veleSessionKey = "vele.session"
public let veleLegacyDefaultsDomain = "org.moonfin.fast"
public let veleLegacyDeviceIdKey = "moonfinfast.deviceId"
public let veleLegacySessionKey = "moonfinfast.session"
public let veleMigrationDoneKey = "vele.migratedFromMoonfinFast"

public func veleMigrateLegacyDefaults(
    to defaults: UserDefaults = .standard,
    legacyDomain: String = veleLegacyDefaultsDomain
) {
    if defaults.bool(forKey: veleMigrationDoneKey) { return }
    let hasDeviceId = !(defaults.string(forKey: veleDeviceIdKey) ?? "").isEmpty
    let hasSession = !(defaults.data(forKey: veleSessionKey)?.isEmpty ?? true)
    if !hasDeviceId || !hasSession {
        let legacyDict = defaults.persistentDomain(forName: legacyDomain)
        let legacySuite = legacyDict == nil ? UserDefaults(suiteName: legacyDomain) : nil
        if !hasDeviceId {
            let oldDeviceId = (legacyDict?[veleLegacyDeviceIdKey] as? String)
                ?? legacySuite?.string(forKey: veleLegacyDeviceIdKey)
            if let oldDeviceId, !oldDeviceId.isEmpty {
                defaults.set(oldDeviceId, forKey: veleDeviceIdKey)
            }
        }
        if !hasSession {
            let oldSession = (legacyDict?[veleLegacySessionKey] as? Data)
                ?? legacySuite?.data(forKey: veleLegacySessionKey)
            if let oldSession, !oldSession.isEmpty {
                defaults.set(oldSession, forKey: veleSessionKey)
            }
        }
    }
    defaults.set(true, forKey: veleMigrationDoneKey)
}

public func veleDeviceId(
    defaults: UserDefaults = .standard,
    legacyDomain: String = veleLegacyDefaultsDomain
) -> String {
    veleMigrateLegacyDefaults(to: defaults, legacyDomain: legacyDomain)
    if let id = defaults.string(forKey: veleDeviceIdKey), !id.isEmpty { return id }
    let id = UUID().uuidString
    defaults.set(id, forKey: veleDeviceIdKey)
    return id
}

public func veleHash(_ s: String) -> String {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 {
        h ^= UInt64(b)
        h = h &* 0x100000001b3
    }
    return String(h, radix: 16)
}

public func veleNormalizeBase(_ url: URL) -> String {
    var s = url.absoluteString
    while s.hasSuffix("/") { s.removeLast() }
    return s
}

public func veleAuthHeader(token: String?, deviceId: String? = nil) -> String {
    let resolvedDeviceId = deviceId ?? veleDeviceId()
    var h = "MediaBrowser Client=\"\(veleClientName)\", Device=\"Mac\", DeviceId=\"\(resolvedDeviceId)\", Version=\"\(veleClientVersion)\""
    if let token, !token.isEmpty { h += ", Token=\"\(token)\"" }
    return h
}

// MARK: - Error

public enum VeleError: LocalizedError {
    case badURL(String)
    case http(Int, String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .badURL(let s): return "地址无效：\(s)"
        case .http(let code, let body): return "HTTP \(code) \(body)"
        case .decoding(let s): return "解析失败：\(s)"
        }
    }
}

// MARK: - Session

public struct VeleSession: Codable, Equatable, Sendable {
    public var serverURL: String
    public var serverName: String
    public var serverId: String
    public var userId: String
    public var userName: String
    public var token: String

    public init(
        serverURL: String,
        serverName: String,
        serverId: String,
        userId: String,
        userName: String,
        token: String
    ) {
        self.serverURL = serverURL
        self.serverName = serverName
        self.serverId = serverId
        self.userId = userId
        self.userName = userName
        self.token = token
    }
}

// MARK: - Media Item

public struct VeleItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var type: String
    public var collectionType: String?
    public var seriesId: String?
    public var seriesName: String?
    public var parentIndexNumber: Int?
    public var indexNumber: Int?
    public var productionYear: Int?
    public var overview: String?
    public var runtimeTicks: Int64?
    public var positionTicks: Int64?
    public var playedPercentage: Double?
    public var played: Bool?
    public var primaryTag: String?
    public var backdropTag: String?
    public var thumbTag: String?
    public var parentThumbItemId: String?
    public var parentThumbTag: String?
    public var seriesPrimaryImageTag: String?
    public var parentBackdropItemId: String?
    public var parentBackdropTag: String?
    public var communityRating: Double?
    public var container: String?

    public init(
        id: String,
        name: String,
        type: String,
        collectionType: String? = nil,
        seriesId: String? = nil,
        seriesName: String? = nil,
        parentIndexNumber: Int? = nil,
        indexNumber: Int? = nil,
        productionYear: Int? = nil,
        overview: String? = nil,
        runtimeTicks: Int64? = nil,
        positionTicks: Int64? = nil,
        playedPercentage: Double? = nil,
        played: Bool? = nil,
        primaryTag: String? = nil,
        backdropTag: String? = nil,
        thumbTag: String? = nil,
        parentThumbItemId: String? = nil,
        parentThumbTag: String? = nil,
        seriesPrimaryImageTag: String? = nil,
        parentBackdropItemId: String? = nil,
        parentBackdropTag: String? = nil,
        communityRating: Double? = nil,
        container: String? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.collectionType = collectionType
        self.seriesId = seriesId
        self.seriesName = seriesName
        self.parentIndexNumber = parentIndexNumber
        self.indexNumber = indexNumber
        self.productionYear = productionYear
        self.overview = overview
        self.runtimeTicks = runtimeTicks
        self.positionTicks = positionTicks
        self.playedPercentage = playedPercentage
        self.played = played
        self.primaryTag = primaryTag
        self.backdropTag = backdropTag
        self.thumbTag = thumbTag
        self.parentThumbItemId = parentThumbItemId
        self.parentThumbTag = parentThumbTag
        self.seriesPrimaryImageTag = seriesPrimaryImageTag
        self.parentBackdropItemId = parentBackdropItemId
        self.parentBackdropTag = parentBackdropTag
        self.communityRating = communityRating
        self.container = container
    }

    public init?(json: [String: Any]) {
        guard let id = json["Id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        self.name = (json["Name"] as? String) ?? ""
        self.type = (json["Type"] as? String) ?? ""
        self.collectionType = json["CollectionType"] as? String
        self.seriesId = json["SeriesId"] as? String
        self.seriesName = json["SeriesName"] as? String
        self.parentIndexNumber = (json["ParentIndexNumber"] as? NSNumber)?.intValue
        self.indexNumber = (json["IndexNumber"] as? NSNumber)?.intValue
        self.productionYear = (json["ProductionYear"] as? NSNumber)?.intValue
        self.overview = json["Overview"] as? String
        self.runtimeTicks = (json["RunTimeTicks"] as? NSNumber)?.int64Value
        let ud = json["UserData"] as? [String: Any]
        self.positionTicks = (ud?["PlaybackPositionTicks"] as? NSNumber)?.int64Value
        self.playedPercentage = (ud?["PlayedPercentage"] as? NSNumber)?.doubleValue
        self.played = ud?["Played"] as? Bool
        let tags = json["ImageTags"] as? [String: Any]
        self.primaryTag = tags?["Primary"] as? String
        self.backdropTag = (json["BackdropImageTags"] as? [Any])?.first as? String
        self.thumbTag = tags?["Thumb"] as? String
        self.parentThumbItemId = json["ParentThumbItemId"] as? String
        self.parentThumbTag = json["ParentThumbImageTag"] as? String
        self.seriesPrimaryImageTag = json["SeriesPrimaryImageTag"] as? String
        self.parentBackdropItemId = json["ParentBackdropItemId"] as? String
        self.parentBackdropTag = (json["ParentBackdropImageTags"] as? [Any])?.first as? String
        self.communityRating = (json["CommunityRating"] as? NSNumber)?.doubleValue
        self.container = json["Container"] as? String
    }
}

public struct VeleHomeRow: Codable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var items: [VeleItem]

    public init(id: String, title: String, items: [VeleItem]) {
        self.id = id
        self.title = title
        self.items = items
    }
}
