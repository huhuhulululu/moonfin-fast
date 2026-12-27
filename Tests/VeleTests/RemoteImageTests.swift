import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import Vele
@testable import VeleCore

final class RemoteImageTests: XCTestCase {
    private enum SyntheticLoadError: Error {
        case notFound
        case httpStatus(Int)
        case decodeFailed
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

    // MARK: - Real HTTP 404 server with VeleImageURLs.cardURL + URLSession + ImageRequestCoordinator

    private final class Local404ImageServer: @unchecked Sendable {
        struct RecordedRequest: Equatable, Sendable {
            let method: String
            let path: String
            let query: [String: String]
        }

        let port: UInt16
        var baseURL: URL {
            URL(string: "http://127.0.0.1:\(port)")!
        }

        private let listenFD: Int32
        private let lock = NSLock()
        private var stopped = false
        private var recorded: [RecordedRequest] = []
        private let acceptExited = DispatchSemaphore(value: 0)
        private let connectionGroup = DispatchGroup()
        private let connectionQueue = DispatchQueue(
            label: "vele.tests.remote-image.404.connection",
            attributes: .concurrent
        )

        init() throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }

            var reuseAddr: Int32 = 1
            _ = withUnsafePointer(to: &reuseAddr) { ptr in
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, ptr, socklen_t(MemoryLayout<Int32>.size))
            }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(0).bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else {
                let err = errno
                _ = Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }

            guard Darwin.listen(fd, 16) == 0 else {
                let err = errno
                _ = Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }

            var boundAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &addrLen)
                }
            }
            guard nameResult == 0 else {
                let err = errno
                _ = Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }

            self.port = UInt16(bigEndian: boundAddr.sin_port)
            self.listenFD = fd

            let acceptQueue = DispatchQueue(label: "vele.tests.remote-image.404.accept")
            acceptQueue.async { [weak self] in
                self?.runAcceptLoop()
            }
        }

        deinit {
            stop()
        }

        func stop() {
            let shouldWait: Bool = lock.withLock {
                if stopped { return false }
                stopped = true
                return true
            }
            guard shouldWait else { return }
            _ = acceptExited.wait(timeout: .now() + 5)
            _ = connectionGroup.wait(timeout: .now() + 5)
        }

        func requests() -> [RecordedRequest] {
            lock.withLock { recorded }
        }

        private func isStopped() -> Bool {
            lock.withLock { stopped }
        }

        private func runAcceptLoop() {
            defer {
                _ = Darwin.close(listenFD)
                acceptExited.signal()
            }

            while !isStopped() {
                var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 25)
                if ready <= 0 || (pfd.revents & Int16(POLLIN)) == 0 {
                    continue
                }
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 {
                    continue
                }
                connectionGroup.enter()
                connectionQueue.async { [weak self] in
                    defer { self?.connectionGroup.leave() }
                    self?.handleClient(clientFD)
                }
            }
        }

        private func handleClient(_ clientFD: Int32) {
            defer {
                _ = Darwin.shutdown(clientFD, Int32(SHUT_WR))
                _ = Darwin.close(clientFD)
            }

            var noSigPipe: Int32 = 1
            _ = withUnsafePointer(to: &noSigPipe) { ptr in
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
            }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            withUnsafePointer(to: &timeout) { ptr in
                _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
                _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            }

            guard let request = readRequest(clientFD) else {
                return
            }
            lock.withLock {
                recorded.append(request)
            }

            let response = Data(
                (
                    "HTTP/1.1 404 Not Found\r\n" +
                    "Content-Type: text/plain\r\n" +
                    "Content-Length: 9\r\n" +
                    "Connection: close\r\n\r\n" +
                    "not found"
                ).utf8
            )
            response.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var totalSent = 0
                while totalSent < response.count {
                    let sent = Darwin.send(
                        clientFD,
                        base.advanced(by: totalSent),
                        response.count - totalSent,
                        0
                    )
                    if sent <= 0 { break }
                    totalSent += sent
                }
            }
        }

        private func readRequest(_ fd: Int32) -> RecordedRequest? {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            let headerDelimiter = Data([13, 10, 13, 10])

            while buffer.count < 65_536 {
                let count = chunk.withUnsafeMutableBytes { ptr in
                    Darwin.recv(fd, ptr.baseAddress, ptr.count, 0)
                }
                if count <= 0 { break }
                buffer.append(contentsOf: chunk[0..<count])
                if buffer.range(of: headerDelimiter) != nil { break }
            }

            guard let headerText = String(data: buffer, encoding: .utf8),
                  let requestLine = headerText.components(separatedBy: "\r\n").first else {
                return nil
            }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { return nil }

            let method = String(parts[0])
            let rawTarget = String(parts[1])
            let components = URLComponents(string: "http://127.0.0.1\(rawTarget)")
            let path = components?.path ?? rawTarget
            var query: [String: String] = [:]
            for item in components?.queryItems ?? [] {
                query[item.name] = item.value ?? ""
            }
            return RecordedRequest(method: method, path: path, query: query)
        }
    }

    private func makeRealHTTPPipeline(
        server: Local404ImageServer,
        clock: CoordinatorTestClock
    ) -> (
        client: VeleClient,
        coordinator: ImageRequestCoordinator<SyntheticLoadedImage>,
        loader: RemoteImage.Loader,
        urlSession: URLSession
    ) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForRequest = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.connectionProxyDictionary = [:]
        let urlSession = URLSession(configuration: cfg)

        let coordinator = ImageRequestCoordinator<SyntheticLoadedImage>(
            negativeTTL: 15,
            clock: { clock.now() },
            loader: { key in
                var request = URLRequest(url: key.url)
                request.timeoutInterval = 10
                let (data, response) = try await urlSession.data(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    throw SyntheticLoadError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? -1)
                }
                guard let image = veleDownsample(data, maxPixel: key.maxPixel) else {
                    throw SyntheticLoadError.decodeFailed
                }
                return SyntheticLoadedImage(image: image)
            }
        )

        let loader: RemoteImage.Loader = { url, maxPixel in
            let key = ImageRequestKey(url: url, maxPixel: maxPixel)
            return (try? await coordinator.load(for: key))?.image
        }

        let sessionModel = VeleSession(
            serverURL: server.baseURL.absoluteString,
            serverName: "synthetic-server",
            serverId: "synthetic-srv-1",
            userId: "synthetic-user-1",
            userName: "synthetic-user",
            token: "synthetic-token-1"
        )
        let client = VeleClient(baseURL: server.baseURL, session: sessionModel)
        return (client, coordinator, loader, urlSession)
    }

    @MainActor
    func testRealHTTP404SeriesPrimaryCardURLCachesFailureAcrossSizes() async throws {
        let server = try Local404ImageServer()
        defer { server.stop() }
        let clock = CoordinatorTestClock(now: 2_000)
        let (client, coordinator, loader, urlSession) = makeRealHTTPPipeline(server: server, clock: clock)
        defer { urlSession.invalidateAndCancel() }

        let episode = VeleItem(
            id: "ep-series-only",
            name: "Synthetic Series Primary Episode",
            type: "Episode",
            seriesId: "series-101",
            seriesPrimaryImageTag: "sp-tag-101"
        )
        let url = try XCTUnwrap(VeleImageURLs.cardURL(for: episode, client: client))

        let model360 = RemoteImageModel()
        await model360.load(url: url, maxPixel: 360, loader: loader)

        let recordedAfterFirst = server.requests()
        XCTAssertEqual(recordedAfterFirst.count, 1)
        XCTAssertEqual(recordedAfterFirst.first?.method, "GET")
        XCTAssertEqual(recordedAfterFirst.first?.path, "/Items/series-101/Images/Primary")
        XCTAssertEqual(recordedAfterFirst.first?.query["tag"], "sp-tag-101")
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        XCTAssertEqual(model360.phase(for: url, maxPixel: 360), .placeholder)

        // Second size within 15 seconds sends no HTTP request and lands in placeholder.
        clock.advance(by: 5)
        let model480 = RemoteImageModel()
        await model480.load(url: url, maxPixel: 480, loader: loader)
        XCTAssertEqual(server.requests().count, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        XCTAssertEqual(model480.phase(for: url, maxPixel: 480), .placeholder)

        // Same series primary with a different maxWidth query item within 15 seconds also adds no request.
        let largerWidthURL = try XCTUnwrap(
            client.imageURL(itemId: "series-101", type: "Primary", tag: "sp-tag-101", maxWidth: 640)
        )
        let model640 = RemoteImageModel()
        await model640.load(url: largerWidthURL, maxPixel: 640, loader: loader)
        XCTAssertEqual(server.requests().count, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        XCTAssertEqual(model640.phase(for: largerWidthURL, maxPixel: 640), .placeholder)

        // After 15 seconds, a new load sends one more request.
        clock.advance(by: 11)
        let modelRetry = RemoteImageModel()
        await modelRetry.load(url: url, maxPixel: 480, loader: loader)
        XCTAssertEqual(server.requests().count, 2)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        XCTAssertEqual(modelRetry.phase(for: url, maxPixel: 480), .placeholder)
    }

    @MainActor
    func testRealHTTP404ParentBackdropCardURLCachesFailureAcrossSizes() async throws {
        let server = try Local404ImageServer()
        defer { server.stop() }
        let clock = CoordinatorTestClock(now: 3_000)
        let (client, coordinator, loader, urlSession) = makeRealHTTPPipeline(server: server, clock: clock)
        defer { urlSession.invalidateAndCancel() }

        let episode = VeleItem(
            id: "ep-parent-backdrop-only",
            name: "Synthetic Parent Backdrop Episode",
            type: "Episode",
            seriesId: "series-202",
            parentBackdropItemId: "parent-202",
            parentBackdropTag: "pb-tag-202"
        )
        let url = try XCTUnwrap(VeleImageURLs.cardURL(for: episode, client: client))

        let model360 = RemoteImageModel()
        await model360.load(url: url, maxPixel: 360, loader: loader)

        let recordedAfterFirst = server.requests()
        XCTAssertEqual(recordedAfterFirst.count, 1)
        XCTAssertEqual(recordedAfterFirst.first?.method, "GET")
        XCTAssertEqual(recordedAfterFirst.first?.path, "/Items/parent-202/Images/Backdrop")
        XCTAssertEqual(recordedAfterFirst.first?.query["tag"], "pb-tag-202")
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        XCTAssertEqual(model360.phase(for: url, maxPixel: 360), .placeholder)

        // Second size within 15 seconds sends no HTTP request and lands in placeholder.
        clock.advance(by: 5)
        let model480 = RemoteImageModel()
        await model480.load(url: url, maxPixel: 480, loader: loader)
        XCTAssertEqual(server.requests().count, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        XCTAssertEqual(model480.phase(for: url, maxPixel: 480), .placeholder)

        // Same parent backdrop with a different maxWidth query item within 15 seconds also adds no request.
        let largerWidthURL = try XCTUnwrap(
            client.imageURL(itemId: "parent-202", type: "Backdrop", tag: "pb-tag-202", maxWidth: 1200)
        )
        let model1200 = RemoteImageModel()
        await model1200.load(url: largerWidthURL, maxPixel: 1200, loader: loader)
        XCTAssertEqual(server.requests().count, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)
        XCTAssertEqual(model1200.phase(for: largerWidthURL, maxPixel: 1200), .placeholder)
    }

    @MainActor
    func testRealHTTP404ItemWithoutImageNextToFallbackItemsHasNoRequestAndNoRecordedFailure() async throws {
        let server = try Local404ImageServer()
        defer { server.stop() }
        let clock = CoordinatorTestClock(now: 4_000)
        let (client, coordinator, loader, urlSession) = makeRealHTTPPipeline(server: server, clock: clock)
        defer { urlSession.invalidateAndCancel() }

        let noImageItem = VeleItem(
            id: "item-no-images",
            name: "Synthetic No Image Item",
            type: "Episode",
            seriesId: "series-none"
        )
        let noImageURL = VeleImageURLs.cardURL(for: noImageItem, client: client)
        XCTAssertNil(noImageURL)

        let noImageModel = RemoteImageModel()
        await noImageModel.load(url: noImageURL, maxPixel: 360, loader: loader)
        XCTAssertEqual(noImageModel.phase(for: noImageURL, maxPixel: 360), .placeholder)
        XCTAssertEqual(server.requests().count, 0)
        XCTAssertEqual(coordinator.negativeEntryCount, 0)

        // Next to the two 404 fallback items on the same server & coordinator:
        let seriesEpisode = VeleItem(
            id: "ep-sp-alongside",
            name: "Synthetic Series Primary",
            type: "Episode",
            seriesId: "series-303",
            seriesPrimaryImageTag: "sp-tag-303"
        )
        let backdropEpisode = VeleItem(
            id: "ep-pb-alongside",
            name: "Synthetic Parent Backdrop",
            type: "Episode",
            seriesId: "series-304",
            parentBackdropItemId: "parent-304",
            parentBackdropTag: "pb-tag-304"
        )

        let spURL = try XCTUnwrap(VeleImageURLs.cardURL(for: seriesEpisode, client: client))
        let pbURL = try XCTUnwrap(VeleImageURLs.cardURL(for: backdropEpisode, client: client))

        let spModel360 = RemoteImageModel()
        let spModel480 = RemoteImageModel()
        await spModel360.load(url: spURL, maxPixel: 360, loader: loader)
        await spModel480.load(url: spURL, maxPixel: 480, loader: loader)
        XCTAssertEqual(spModel360.phase(for: spURL, maxPixel: 360), .placeholder)
        XCTAssertEqual(spModel480.phase(for: spURL, maxPixel: 480), .placeholder)
        XCTAssertEqual(server.requests().count, 1)
        XCTAssertEqual(coordinator.negativeEntryCount, 1)

        let pbModel360 = RemoteImageModel()
        let pbModel480 = RemoteImageModel()
        await pbModel360.load(url: pbURL, maxPixel: 360, loader: loader)
        await pbModel480.load(url: pbURL, maxPixel: 480, loader: loader)
        XCTAssertEqual(pbModel360.phase(for: pbURL, maxPixel: 360), .placeholder)
        XCTAssertEqual(pbModel480.phase(for: pbURL, maxPixel: 480), .placeholder)
        XCTAssertEqual(server.requests().count, 2)
        XCTAssertEqual(coordinator.negativeEntryCount, 2)

        // Re-check no-image item next to them: stays placeholder, adds neither request nor failure.
        let noImageModel480 = RemoteImageModel()
        await noImageModel480.load(url: noImageURL, maxPixel: 480, loader: loader)
        XCTAssertEqual(noImageModel480.phase(for: noImageURL, maxPixel: 480), .placeholder)
        XCTAssertEqual(server.requests().count, 2)
        XCTAssertEqual(coordinator.negativeEntryCount, 2)
    }
}
