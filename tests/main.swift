import Foundation

func check(_ cond: Bool, _ msg: String) {
    if cond { print("ok   \(msg)") } else { print("FAIL \(msg)"); exit(1) }
}

let base = URL(string: "http://127.0.0.1:18096")!
let sem = DispatchSemaphore(value: 0)

Task {
    do {
        do {
            _ = try await MFClient.login(baseURL: base, username: "alice", password: "bad")
            check(false, "bad password should fail")
        } catch {
            check(true, "bad password rejected")
        }
        let s = try await MFClient.login(baseURL: base, username: "alice", password: "secret")
        check(s.token == "tok123", "login token")
        check(s.userId == "u1", "login userId")
        check(s.serverName == "MockJellyfin", "serverName from /System/Info/Public")
        check(s.serverId == "srv1", "serverId")
        let c = MFClient(baseURL: base, session: s)
        let views = try await c.views()
        check(views.count == 3 && views[0].collectionType == "movies", "views collectionType")
        let resume = try await c.resume(limit: 20)
        check(resume.count == 1 && resume[0].positionTicks == 1234567890, "resume positionTicks")
        check(resume[0].playedPercentage == 42.5, "resume playedPercentage")
        check(resume[0].primaryTag == "tagA" && resume[0].backdropTag == "bdA", "resume image tags")
        let next = try await c.nextUp(limit: 20)
        check(next.count == 1 && next[0].parentThumbItemId == "s1", "nextup parentThumbItemId")
        let latest = try await c.latest(parentId: "lib1", limit: 20)
        check(latest.count == 1 && latest[0].name == "Oppenheimer", "latest array form")
        let embyLatest = try await c.latest(parentId: "lib3", limit: 20)
        check(embyLatest.count == 1 && embyLatest[0].name == "EmbyLatest", "emby latest fallback /Users/{id}/Items/Latest")
        let search = try await c.items(searchTerm: "Dune", limit: 60)
        check(search.count == 1 && search[0].name == "Dune Dune", "search items")
        let seasons = try await c.seasons(seriesId: "s1")
        check(seasons.count == 1 && seasons[0].id == "se1", "seasons")
        let eps = try await c.episodes(seriesId: "s1", seasonId: "se1")
        check(eps.count == 1 && eps[0].indexNumber == 1, "episodes")
        let info = try await c.playbackInfo(itemId: "m1")
        let src = (info["MediaSources"] as? [[String: Any]])?.first
        check(src?["Container"] as? String == "mkv", "playbackInfo container")
        let turl = c.playbackURL(itemId: "m1", mediaSourceId: "m1src", container: "mkv",
                                 supportsDirectPlay: false, transcodingURL: src?["TranscodingUrl"] as? String,
                                 playSessionId: "ps1")
        check(turl?.absoluteString.contains("master.m3u8") == true, "transcode url path")
        check(turl?.absoluteString.contains("api_key=tok123") == true, "transcode url api_key")
        let durl = c.playbackURL(itemId: "m2", mediaSourceId: "m2", container: "mp4",
                                 supportsDirectPlay: true, transcodingURL: nil, playSessionId: "ps2")
        check(durl?.absoluteString.contains("/Videos/m2/stream") == true, "direct url path")
        check(durl?.absoluteString.contains("Static=true") == true, "direct url Static")
        let img = c.imageURL(itemId: "m1", type: "Primary", tag: "tagA", maxWidth: 320)
        check(img?.absoluteString.contains("/Items/m1/Images/Primary") == true, "image url path")
        check(img?.absoluteString.contains("maxWidth=320") == true, "image url maxWidth")
        check(img?.absoluteString.contains("api_key=tok123") == true, "image url api_key")
        await c.reportStart(itemId: "m1", mediaSourceId: "m1src", playSessionId: "ps1", positionTicks: 10)
        await c.reportProgress(itemId: "m1", mediaSourceId: "m1src", playSessionId: "ps1", positionTicks: 20, isPaused: false)
        await c.reportStopped(itemId: "m1", mediaSourceId: "m1src", playSessionId: "ps1", positionTicks: 30)
        let rows = [MFHomeRow(id: "resume", title: "继续观看", items: resume)]
        MFCache.shared.saveHome(rows, session: s)
        let loaded = MFCache.shared.loadHome(session: s)
        check(loaded?.first?.items.first?.id == "m1", "cache roundtrip")
        MFCache.shared.clear(session: s)
        check(MFCache.shared.loadHome(session: s) == nil, "cache clear")
        print("ALL OK")
    } catch {
        print("FAIL \(error)")
        exit(2)
    }
    sem.signal()
}
sem.wait()
