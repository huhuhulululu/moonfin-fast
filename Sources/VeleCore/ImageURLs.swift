import Foundation

/// The app builds image URLs only through `VeleImageURLs`.
/// Every non-nil URL returned here is guaranteed to carry a non-blank `tag`,
/// whereas `VeleClient.imageURL` does not guarantee a tag.
public enum VeleImageURLs {
    private static func nonBlank(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func taggedURL(
        itemId: String?,
        type: String,
        tag: String?,
        maxWidth: Int?,
        client: VeleClient
    ) -> URL? {
        guard let itemId = nonBlank(itemId),
              let tag = nonBlank(tag) else {
            return nil
        }
        return client.imageURL(itemId: itemId, type: type, tag: tag, maxWidth: maxWidth)
    }

    public static func backdropURL(for item: VeleItem, client: VeleClient) -> URL? {
        if let url = taggedURL(itemId: item.id, type: "Backdrop", tag: item.backdropTag, maxWidth: 1200, client: client) {
            return url
        }
        if let url = taggedURL(itemId: item.parentBackdropItemId, type: "Backdrop", tag: item.parentBackdropTag, maxWidth: 1200, client: client) {
            return url
        }
        if let url = taggedURL(itemId: item.parentThumbItemId, type: "Thumb", tag: item.parentThumbTag, maxWidth: 600, client: client) {
            return url
        }
        return nil
    }

    public static func thumbURL(for item: VeleItem, maxWidth: Int? = 320, client: VeleClient) -> URL? {
        if let url = taggedURL(itemId: item.parentThumbItemId, type: "Thumb", tag: item.parentThumbTag, maxWidth: maxWidth, client: client) {
            return url
        }
        return taggedURL(itemId: item.id, type: "Thumb", tag: item.thumbTag, maxWidth: maxWidth, client: client)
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
        case "Primary":
            return taggedURL(itemId: item.id, type: "Primary", tag: item.primaryTag, maxWidth: maxWidth, client: client)
        default:
            return nil
        }
    }

    public static func cardURL(for item: VeleItem, client: VeleClient) -> URL? {
        if let url = taggedURL(itemId: item.id, type: "Primary", tag: item.primaryTag, maxWidth: 320, client: client) {
            return url
        }
        if let url = taggedURL(itemId: item.seriesId, type: "Primary", tag: item.seriesPrimaryImageTag, maxWidth: 320, client: client) {
            return url
        }
        if let url = taggedURL(itemId: item.parentThumbItemId, type: "Thumb", tag: item.parentThumbTag, maxWidth: 400, client: client) {
            return url
        }
        if let url = taggedURL(itemId: item.parentBackdropItemId, type: "Backdrop", tag: item.parentBackdropTag, maxWidth: 600, client: client) {
            return url
        }
        return nil
    }
}
