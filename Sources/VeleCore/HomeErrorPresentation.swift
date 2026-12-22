import Foundation

public enum HomeErrorKind: Equatable, Hashable, Sendable {
    case home
    case other
    case search
}

public enum HomeErrorEffect: Equatable, Hashable, Sendable {
    case retry(hasHomeError: Bool)
    case dismissOtherError
}

public enum HomeErrorAction: Equatable, Hashable, Sendable {
    case retryHome
    case dismissOtherError
    case retrySearch

    public var effect: HomeErrorEffect {
        switch self {
        case .retryHome:
            return .retry(hasHomeError: true)
        case .dismissOtherError:
            return .dismissOtherError
        case .retrySearch:
            return .retry(hasHomeError: false)
        }
    }

    @MainActor
    public func perform(
        retry: (Bool) -> Void,
        dismissOtherError: () -> Void
    ) {
        switch effect {
        case .retry(let hasHomeError):
            retry(hasHomeError)
        case .dismissOtherError:
            dismissOtherError()
        }
    }

    @MainActor
    @discardableResult
    public func perform<Item: Sendable>(
        searchFlow: HomeSearchFlow<Item>,
        dismissOtherError: () -> Void
    ) -> HomeRetryAction {
        var result: HomeRetryAction = .none
        perform(
            retry: { hasHomeError in
                result = searchFlow.retry(hasHomeError: hasHomeError)
            },
            dismissOtherError: dismissOtherError
        )
        return result
    }
}

public struct HomeErrorItem: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let kind: HomeErrorKind
    public let message: String
    public let action: HomeErrorAction
    public let actionTitle: String

    public init(
        id: String,
        kind: HomeErrorKind,
        message: String,
        action: HomeErrorAction,
        actionTitle: String
    ) {
        self.id = id
        self.kind = kind
        self.message = message
        self.action = action
        self.actionTitle = actionTitle
    }
}

public struct HomeErrorPresentation: Equatable, Sendable {
    public let searchFailure: HomeErrorItem?
    public let fullPageHomeFailure: HomeErrorItem?
    public let banners: [HomeErrorItem]

    public var presentedErrors: [HomeErrorItem] {
        if let searchFailure {
            return [searchFailure]
        }
        var items = banners
        if let fullPageHomeFailure {
            items.append(fullPageHomeFailure)
        }
        return items
    }

    public var offeredActions: [HomeErrorAction] {
        presentedErrors.map(\.action)
    }

    public var showsFullPageHomeFailure: Bool {
        fullPageHomeFailure != nil
    }

    public init(
        homeState: VeleHomeState,
        searchState: HomeSearchState = HomeSearchState()
    ) {
        if searchState.isShowingSearch {
            if !searchState.isSearching, let message = searchState.searchError {
                self.searchFailure = HomeErrorItem(
                    id: "search",
                    kind: .search,
                    message: message,
                    action: .retrySearch,
                    actionTitle: "重试"
                )
            } else {
                self.searchFailure = nil
            }
            self.fullPageHomeFailure = nil
            self.banners = []
            return
        }

        self.searchFailure = nil

        var collectedBanners: [HomeErrorItem] = []
        if let otherError = homeState.otherError {
            collectedBanners.append(
                HomeErrorItem(
                    id: "other",
                    kind: .other,
                    message: otherError,
                    action: .dismissOtherError,
                    actionTitle: "关闭"
                )
            )
        }

        if homeState.rows.isEmpty {
            if !homeState.isLoading, let homeError = homeState.homeError {
                self.fullPageHomeFailure = HomeErrorItem(
                    id: "home",
                    kind: .home,
                    message: homeError,
                    action: .retryHome,
                    actionTitle: "重试"
                )
            } else {
                self.fullPageHomeFailure = nil
            }
        } else {
            self.fullPageHomeFailure = nil
            if let homeError = homeState.homeError {
                collectedBanners.append(
                    HomeErrorItem(
                        id: "home",
                        kind: .home,
                        message: homeError,
                        action: .retryHome,
                        actionTitle: "重试"
                    )
                )
            }
        }

        self.banners = collectedBanners
    }
}
