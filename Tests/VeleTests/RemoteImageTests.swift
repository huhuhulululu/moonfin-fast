import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Vele
@testable import VeleCore

final class RemoteImageTests: XCTestCase {
    private enum SyntheticLoadError: Error {
        case notFound
    }

    private struct SyntheticLoadedImage: @unchecked Sendable {
        let image: NSImage
    }

    private final class CoordinatorTestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var currentTime: TimeInterval
        private var attempts = 0
        private var failNext = true

        init(now: TimeInterval) {
            self.currentTime = now
        }

        func now() -> TimeInterval {
            lock.withLock { currentTime }
        }

        func advance(by seconds: TimeInterval) {
            lock.withLock { currentTime += seconds }
        }

        func setShouldFail(_ value: Bool) {
            lock.withLock { failNext = value }
        }

        func recordAttemptAndShouldFail() -> Bool {
            lock.withLock {
                attempts += 1
                return failNext
            }
        }

        func attemptCount() -> Int {
            lock.withLock { attempts }
        }
    }

    @MainActor
    private final class ControlledImageLoader {
        struct Request: Equatable {
            let url: URL
            let maxPixel: Int
        }

        private(set) var requests: [Request] = []
        private var continuations: [URL: [CheckedContinuation<NSImage?, Never>]] = [:]

        func load(url: URL, maxPixel: Int) async -> NSImage? {
            requests.append(Request(url: url, maxPixel: maxPixel))
            return await withCheckedContinuation { continuation in
                continuations[url, default: []].append(continuation)
            }
        }

        func pendingCount(for url: URL) -> Int {
            continuations[url]?.count ?? 0
        }

        func resume(_ url: URL, with image: NSImage?) {
            guard var queue = continuations[url], !queue.isEmpty else {
                XCTFail("No pending load continuation for URL")
                return
            }
            let continuation = queue.removeFirst()
            continuations[url] = queue
            continuation.resume(returning: image)
        }
    }

    @MainActor
    private final class MutableHostState: ObservableObject {
        @Published var url: URL?
        @Published var maxPixel: Int
        @Published var visible: Bool

        init(url: URL?, maxPixel: Int = 360, visible: Bool = true) {
            self.url = url
            self.maxPixel = maxPixel
            self.visible = visible
        }
    }

    private struct RemoteImageHarness: View {
        @ObservedObject var hostState: MutableHostState
        let placeholderTitle: String
        let placeholderSystemImage: String
        let loadImage: RemoteImage.Loader
        let makeModel: () -> RemoteImageModel

        var body: some View {
            if hostState.visible {
                RemoteImage(
                    url: hostState.url,
                    maxPixel: hostState.maxPixel,
                    placeholderTitle: placeholderTitle,
                    placeholderSystemImage: placeholderSystemImage,
                    loadImage: loadImage,
                    model: makeModel()
                )
                .frame(width: 176, height: 264)
            } else {
                Color.clear.frame(width: 176, height: 264)
            }
        }
    }

    private var savedMigrationDone: Any?
    private var savedSessionData: Any?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedMigrationDone = defaults.object(forKey: veleMigrationDoneKey)
        savedSessionData = defaults.object(forKey: veleSessionKey)
        defaults.set(true, forKey: veleMigrationDoneKey)
        defaults.removeObject(forKey: veleSessionKey)
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        if let savedMigrationDone {
            defaults.set(savedMigrationDone, forKey: veleMigrationDoneKey)
        } else {
            defaults.removeObject(forKey: veleMigrationDoneKey)
        }
        if let savedSessionData {
            defaults.set(savedSessionData, forKey: veleSessionKey)
        } else {
            defaults.removeObject(forKey: veleSessionKey)
        }
        super.tearDown()
    }

    private func syntheticURL(_ id: String, tag: String = "t1") -> URL {
        URL(string: "https://example.invalid/Items/\(id)/Images/Primary?tag=\(tag)")!
    }

    private func syntheticImage(width: CGFloat = 4, height: CGFloat = 4) -> NSImage {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.gray.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.unlockFocus()
        return image
    }

    @MainActor
    private func makeOffscreenWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func mount<V: View>(_ view: V, in window: NSWindow) -> NSHostingView<V> {
        let hostingView = NSHostingView(rootView: view)
        hostingView.frame = NSRect(x: 0, y: 0, width: 320, height: 320)
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        return hostingView
    }

    @MainActor
    private func spinMainRunLoop(timeout: TimeInterval = 2.0, until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    @MainActor
    private func spinBriefly(_ duration: TimeInterval = 0.08) {
        let deadline = Date(timeIntervalSinceNow: duration)
        while Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    // MARK: - Symbol mapping

    func testSymbolNameMapping() {
        XCTAssertEqual(RemoteImage.symbolName(for: "Episode"), "tv")
        XCTAssertEqual(RemoteImage.symbolName(for: "Series"), "tv")
        XCTAssertEqual(RemoteImage.symbolName(for: "Season"), "tv")
        XCTAssertEqual(RemoteImage.symbolName(for: "Movie"), "film")
        XCTAssertEqual(RemoteImage.symbolName(for: "Other"), "film")
    }

    // MARK: - No address

    @MainActor
    func testNilURLShowsPlaceholderImmediatelyWithoutRequest() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: nil)

        _ = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Movie",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        XCTAssertEqual(model.phase(for: nil, maxPixel: 360), .placeholder)
        spinBriefly()
        XCTAssertEqual(model.phase(for: nil, maxPixel: 360), .placeholder)
        XCTAssertTrue(loader.requests.isEmpty, "Nil URL must not issue any image request")
    }

    // MARK: - Success

    @MainActor
    func testLoadSuccessTransitionsFromLoadingToImage() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let url = syntheticURL("item-ok")
        let expectedImage = syntheticImage(width: 8, height: 12)
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: url, maxPixel: 480)

        _ = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Movie",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        spinMainRunLoop { loader.pendingCount(for: url) == 1 }
        XCTAssertEqual(loader.requests, [.init(url: url, maxPixel: 480)])
        XCTAssertEqual(model.phase(for: url, maxPixel: 480), .loading)

        loader.resume(url, with: expectedImage)
        spinMainRunLoop {
            if case .image = model.phase(for: url, maxPixel: 480) { return true }
            return false
        }

        XCTAssertEqual(model.phase(for: url, maxPixel: 480), .image(expectedImage))
        XCTAssertEqual(loader.requests.count, 1)
    }

    // MARK: - Failure

    @MainActor
    func testLoadFailureTransitionsToPlaceholderAndDoesNotRetryByItself() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let url = syntheticURL("item-404")
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: url)

        _ = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Episode",
                placeholderSystemImage: "tv",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        spinMainRunLoop { loader.pendingCount(for: url) == 1 }
        XCTAssertEqual(model.phase(for: url, maxPixel: 360), .loading)

        loader.resume(url, with: nil)
        spinMainRunLoop { model.phase(for: url, maxPixel: 360) == .placeholder }

        XCTAssertEqual(model.phase(for: url, maxPixel: 360), .placeholder)
        spinBriefly(0.15)
        XCTAssertEqual(loader.requests.count, 1, "Failed RemoteImage must not retry by itself or request another URL")
        XCTAssertEqual(loader.requests.first?.url, url)
    }

    // MARK: - Address changes during load, after success, and after failure

    @MainActor
    func testAddressChangeDuringLoadClearsOldRequestAndLoadsNewAddress() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let urlA = syntheticURL("item-a", tag: "ta")
        let urlB = syntheticURL("item-b", tag: "tb")
        let imageA = syntheticImage(width: 4, height: 4)
        let imageB = syntheticImage(width: 6, height: 6)
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: urlA)

        let hostingView = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Item",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        spinMainRunLoop { loader.pendingCount(for: urlA) == 1 }
        XCTAssertEqual(model.phase(for: urlA, maxPixel: 360), .loading)

        // Change URL while urlA is still in flight
        hostState.url = urlB
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.phase(for: urlB, maxPixel: 360), .loading)

        spinMainRunLoop { loader.pendingCount(for: urlB) == 1 }

        // Late answer for old urlA must not alter state while urlB is loading
        loader.resume(urlA, with: imageA)
        spinBriefly()
        XCTAssertEqual(
            model.phase(for: urlB, maxPixel: 360),
            .loading,
            "Late image for old URL must not overwrite loading state of new URL"
        )

        // Now resolve urlB
        loader.resume(urlB, with: imageB)
        spinMainRunLoop { model.phase(for: urlB, maxPixel: 360) == .image(imageB) }
        XCTAssertEqual(model.phase(for: urlB, maxPixel: 360), .image(imageB))
    }

    @MainActor
    func testLateAnswersForOldAddressesAfterNewAddressSettledChangeNothing() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let urlA = syntheticURL("item-old", tag: "told")
        let urlB = syntheticURL("item-new", tag: "tnew")
        let urlC = syntheticURL("item-c", tag: "tc")
        let urlD = syntheticURL("item-d", tag: "td")
        let imageA = syntheticImage(width: 4, height: 4)
        let imageB = syntheticImage(width: 8, height: 8)
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: urlA)

        let hostingView = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Item",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        spinMainRunLoop { loader.pendingCount(for: urlA) == 1 }

        // Switch to urlB and succeed with imageB first
        hostState.url = urlB
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { loader.pendingCount(for: urlB) == 1 }
        loader.resume(urlB, with: imageB)
        spinMainRunLoop { model.phase(for: urlB, maxPixel: 360) == .image(imageB) }

        // Late failure (nil) for old urlA must not overwrite imageB
        loader.resume(urlA, with: nil)
        spinBriefly()
        XCTAssertEqual(
            model.phase(for: urlB, maxPixel: 360),
            .image(imageB),
            "Late failure for old URL must not overwrite loaded image of new URL"
        )

        // Switch from loaded urlB to urlC (old image must not stay), then to urlD which fails,
        // then resume old urlC late with an image -> must not replace urlD's placeholder
        hostState.url = urlC
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            model.phase(for: urlC, maxPixel: 360),
            .loading,
            "Switching from loaded urlB to urlC must not keep old image"
        )
        spinMainRunLoop { loader.pendingCount(for: urlC) == 1 }

        hostState.url = urlD
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { loader.pendingCount(for: urlD) == 1 }
        loader.resume(urlD, with: nil)
        spinMainRunLoop { model.phase(for: urlD, maxPixel: 360) == .placeholder }

        loader.resume(urlC, with: imageA)
        spinBriefly()
        XCTAssertEqual(
            model.phase(for: urlD, maxPixel: 360),
            .placeholder,
            "Late image for old URL must not replace placeholder of failed current URL"
        )

        // Switch to urlA again (pending), then switch to nil, then resume urlA late -> stays placeholder
        hostState.url = urlA
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { loader.pendingCount(for: urlA) == 1 }

        hostState.url = nil
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(model.phase(for: nil, maxPixel: 360), .placeholder)

        loader.resume(urlA, with: imageA)
        spinBriefly()
        XCTAssertEqual(
            model.phase(for: nil, maxPixel: 360),
            .placeholder,
            "Late image after switching to nil URL must not change placeholder state"
        )
    }

    @MainActor
    func testLateAnswerFromEarlierRequestForSameAddressDoesNotCorruptReload() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let urlA = syntheticURL("item-aba-a", tag: "ta")
        let urlB = syntheticURL("item-aba-b", tag: "tb")
        let staleImage = syntheticImage(width: 3, height: 3)
        let freshImage = syntheticImage(width: 10, height: 10)
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: urlA)

        let hostingView = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic ABA",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        // Request 1 for urlA starts and stays pending
        spinMainRunLoop { loader.pendingCount(for: urlA) == 1 }

        // Switch to urlB and back to urlA (Request 2 for urlA starts)
        hostState.url = urlB
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { loader.pendingCount(for: urlB) == 1 }

        hostState.url = urlA
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { loader.pendingCount(for: urlA) == 2 }

        // Resolve Request 1 (the stale request for urlA) late: must be ignored
        loader.resume(urlA, with: staleImage)
        spinBriefly()
        XCTAssertEqual(
            model.phase(for: urlA, maxPixel: 360),
            .loading,
            "Stale earlier request for same URL must not settle current reload"
        )

        // Resolve Request 2 (the active request for urlA)
        loader.resume(urlA, with: freshImage)
        spinMainRunLoop { model.phase(for: urlA, maxPixel: 360) == .image(freshImage) }
        XCTAssertEqual(model.phase(for: urlA, maxPixel: 360), .image(freshImage))

        // Drain leftover urlB continuation cleanly
        loader.resume(urlB, with: nil)
        spinBriefly()
        XCTAssertEqual(model.phase(for: urlA, maxPixel: 360), .image(freshImage))
    }

    @MainActor
    func testAddressChangeAfterFailureDoesNotKeepOldFailure() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let urlFail = syntheticURL("item-fail", tag: "tf")
        let urlNext = syntheticURL("item-next", tag: "tn")
        let nextImage = syntheticImage(width: 5, height: 5)
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: urlFail)

        let hostingView = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Item",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        spinMainRunLoop { loader.pendingCount(for: urlFail) == 1 }
        loader.resume(urlFail, with: nil)
        spinMainRunLoop { model.phase(for: urlFail, maxPixel: 360) == .placeholder }

        // Change to a new address: old failure must disappear immediately (enter loading)
        hostState.url = urlNext
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            model.phase(for: urlNext, maxPixel: 360),
            .loading,
            "Changing URL after a failure must clear the old failure immediately"
        )

        spinMainRunLoop { loader.pendingCount(for: urlNext) == 1 }
        XCTAssertEqual(model.phase(for: urlNext, maxPixel: 360), .loading)

        loader.resume(urlNext, with: nextImage)
        spinMainRunLoop { model.phase(for: urlNext, maxPixel: 360) == .image(nextImage) }
        XCTAssertEqual(model.phase(for: urlNext, maxPixel: 360), .image(nextImage))
    }

    @MainActor
    func testCancelledLoadDoesNotRecordFailure() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let url = syntheticURL("item-cancel", tag: "tc")
        let loader = ControlledImageLoader()
        let model = RemoteImageModel()
        let hostState = MutableHostState(url: url, visible: true)

        let hostingView = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Cancel",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: { model }
            ),
            in: window
        )

        spinMainRunLoop { loader.pendingCount(for: url) == 1 }
        XCTAssertEqual(model.phase(for: url, maxPixel: 360), .loading)

        // Disappear while loading -> task is cancelled; loader returning nil must not mark failed
        hostState.visible = false
        hostingView.layoutSubtreeIfNeeded()
        spinBriefly()

        loader.resume(url, with: nil)
        spinBriefly()
        XCTAssertEqual(
            model.phase(for: url, maxPixel: 360),
            .loading,
            "Cancelled load returning nil must not be recorded as a failed image"
        )
    }

    // MARK: - Second appearance after a failure

    @MainActor
    func testSecondAppearanceAfterFailureAsksLoaderAgainAndCanSucceed() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let url = syntheticURL("item-reappear", tag: "tr")
        let recoveredImage = syntheticImage(width: 7, height: 7)
        let loader = ControlledImageLoader()
        var currentModel = RemoteImageModel()
        let hostState = MutableHostState(url: url, visible: true)

        let hostingView = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic Item",
                placeholderSystemImage: "film",
                loadImage: { url, maxPixel in await loader.load(url: url, maxPixel: maxPixel) },
                makeModel: {
                    let created = RemoteImageModel()
                    currentModel = created
                    return created
                }
            ),
            in: window
        )

        // First appearance fails
        spinMainRunLoop { loader.pendingCount(for: url) == 1 }
        loader.resume(url, with: nil)
        spinMainRunLoop { currentModel.phase(for: url, maxPixel: 360) == .placeholder }
        XCTAssertEqual(loader.requests.count, 1)

        // View disappears
        hostState.visible = false
        hostingView.layoutSubtreeIfNeeded()
        spinBriefly()

        // Second appearance asks loader again
        hostState.visible = true
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { loader.pendingCount(for: url) == 1 }
        XCTAssertEqual(loader.requests.count, 2, "Second appearance after failure should ask the loader again")
        XCTAssertEqual(currentModel.phase(for: url, maxPixel: 360), .loading)

        loader.resume(url, with: recoveredImage)
        spinMainRunLoop { currentModel.phase(for: url, maxPixel: 360) == .image(recoveredImage) }
        XCTAssertEqual(currentModel.phase(for: url, maxPixel: 360), .image(recoveredImage))
    }

    @MainActor
    func testReusedModelReloadsOnSecondAppearanceAfterFailure() async {
        let url = syntheticURL("item-reuse-model", tag: "trm")
        let recoveredImage = syntheticImage(width: 6, height: 6)
        let model = RemoteImageModel()
        var callCount = 0

        await model.load(url: url, maxPixel: 360) { _, _ in
            callCount += 1
            return nil
        }
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(model.phase(for: url, maxPixel: 360), .placeholder)

        // Second appearance on the same model clears failure and asks again
        await model.load(url: url, maxPixel: 360) { _, _ in
            callCount += 1
            return recoveredImage
        }
        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(model.phase(for: url, maxPixel: 360), .image(recoveredImage))
    }

    @MainActor
    func testSecondAppearanceRespectsImageRequestCoordinator15SecondNegativeTTL() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let url = syntheticURL("item-ttl", tag: "tttl")
        let recoveredImage = syntheticImage(width: 9, height: 9)

        let testClock = CoordinatorTestClock(now: 1_000)

        let coordinator = ImageRequestCoordinator<SyntheticLoadedImage>(
            negativeTTL: 15,
            clock: { testClock.now() },
            loader: { _ in
                if testClock.recordAttemptAndShouldFail() {
                    throw SyntheticLoadError.notFound
                }
                return SyntheticLoadedImage(image: recoveredImage)
            }
        )

        let coordinatorLoader: RemoteImage.Loader = { url, maxPixel in
            let key = ImageRequestKey(url: url, maxPixel: maxPixel)
            return (try? await coordinator.load(for: key))?.image
        }

        var currentModel = RemoteImageModel()
        let hostState = MutableHostState(url: url, visible: true)
        let hostingView = mount(
            RemoteImageHarness(
                hostState: hostState,
                placeholderTitle: "Synthetic TTL",
                placeholderSystemImage: "film",
                loadImage: coordinatorLoader,
                makeModel: {
                    let created = RemoteImageModel()
                    currentModel = created
                    return created
                }
            ),
            in: window
        )

        // Appearance 1 at t = 1000: fails (404), shows placeholder, 1 fetch
        spinMainRunLoop { currentModel.phase(for: url, maxPixel: 360) == .placeholder }
        XCTAssertEqual(testClock.attemptCount(), 1)

        // Disappear, advance clock by 5s (< 15s negative TTL), reappear
        hostState.visible = false
        hostingView.layoutSubtreeIfNeeded()
        spinBriefly()

        testClock.advance(by: 5)
        testClock.setShouldFail(false)

        hostState.visible = true
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { currentModel.phase(for: url, maxPixel: 360) == .placeholder }
        spinBriefly()
        XCTAssertEqual(
            testClock.attemptCount(),
            1,
            "Within 15 seconds after a failure, second appearance must not trigger a second underlying request"
        )
        XCTAssertEqual(currentModel.phase(for: url, maxPixel: 360), .placeholder)

        // Disappear, advance clock past 15s TTL, reappear -> asks again and succeeds
        hostState.visible = false
        hostingView.layoutSubtreeIfNeeded()
        spinBriefly()

        testClock.advance(by: 11)

        hostState.visible = true
        hostingView.layoutSubtreeIfNeeded()
        spinMainRunLoop { currentModel.phase(for: url, maxPixel: 360) == .image(recoveredImage) }
        XCTAssertEqual(testClock.attemptCount(), 2, "After 15 seconds, second appearance may request again")
        XCTAssertEqual(currentModel.phase(for: url, maxPixel: 360), .image(recoveredImage))
    }

    // MARK: - MediaCard hosting check with placeholder

    @MainActor
    func testMediaCardMountsCleanlyWithPlaceholderItem() {
        let window = makeOffscreenWindow()
        defer { window.contentView = nil }
        let state = AppState()
        let item = VeleItem(
            id: "card-no-image",
            name: "Synthetic Card Title",
            type: "Movie",
            productionYear: 2024
        )

        let hostingView = mount(
            MediaCard(item: item)
                .environmentObject(state)
                .frame(width: 200, height: 320),
            in: window
        )
        spinBriefly()
        XCTAssertEqual(hostingView.fittingSize, NSSize(width: 200, height: 320))
    }
}
