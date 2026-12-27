import Foundation
import VeleCore

public struct PlaybackRequest: Identifiable {
    public let id = UUID()
    public let item: VeleItem
    public let url: URL
    public let mediaSourceId: String
    public let playSessionId: String
    // true = url 是服务端直连流（mkv 等 AVPlayer 不认的容器），由本机 ffmpeg -c copy 转封成 HLS 再喂 AVPlayer
    public let localRemux: Bool
    public let client: VeleClient?

    public init(
        item: VeleItem,
        url: URL,
        mediaSourceId: String,
        playSessionId: String,
        localRemux: Bool,
        client: VeleClient? = nil
    ) {
        self.item = item
        self.url = url
        self.mediaSourceId = mediaSourceId
        self.playSessionId = playSessionId
        self.localRemux = localRemux
        self.client = client
    }
}
