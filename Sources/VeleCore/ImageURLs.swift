import Foundation

public enum VeleImageURLs {
    public static func backdropURL(for item: VeleItem, client: VeleClient) -> URL? {
        if let tag = item.backdropTag {
            return client.imageURL(itemId: item.id, type: "Backdrop", tag: tag, maxWidth: 1200)
        }
        if let pid = item.parentThumbItemId, let ptag = item.parentThumbTag {
            return client.imageURL(itemId: pid, type: "Thumb", tag: ptag, maxWidth: 600)
        }
        return client.imageURL(itemId: item.id, type: "Backdrop", maxWidth: 1200)
    }

    public static func thumbURL(for item: VeleItem, maxWidth: Int? = 320, client: VeleClient) -> URL? {
        if let pid = item.parentThumbItemId, let ptag = item.parentThumbTag {
            return client.imageURL(itemId: pid, type: "Thumb", tag: ptag, maxWidth: maxWidth)
        }
        return client.imageURL(itemId: item.id, type: "Thumb", tag: item.thumbTag, maxWidth: maxWidth)
    }

    public static func imageURL(
        for item: VeleItem,
        type: String,
        maxWidth: Int? = 320,
        client: VeleClient
    ) -> URL? {
        switch type {
        case "Backdrop":
            return backdropURL(for: item, client: client)
        case "Thumb":
            return thumbURL(for: item, maxWidth: maxWidth, client: client)
        default:
            return client.imageURL(itemId: item.id, type: type, tag: item.primaryTag, maxWidth: maxWidth)
        }
    }

    public static func cardURL(for item: VeleItem, client: VeleClient) -> URL? {
        if item.primaryTag != nil {
            return imageURL(for: item, type: "Primary", maxWidth: 320, client: client)
        }
        if let pid = item.parentThumbItemId, let ptag = item.parentThumbTag {
            return client.imageURL(itemId: pid, type: "Thumb", tag: ptag, maxWidth: 400)
        }
        return imageURL(for: item, type: "Primary", maxWidth: 320, client: client)
    }
}
