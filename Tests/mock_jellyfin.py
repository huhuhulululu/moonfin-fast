import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

def item(id, name, typ, **kw):
    d = {"Id": id, "Name": name, "Type": typ}
    d.update(kw)
    return d

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        body = b'' if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        if obj is not None:
            self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _has_test_device(self):
        return 'DeviceId="fixture-' in self.headers.get('Authorization', '')

    def do_GET(self):
        u = urlparse(self.path)
        p = u.path
        q = parse_qs(u.query)
        if not self._has_test_device() and (p != '/System/Info/Public' or 'Authorization' in self.headers):
            return self._send(403, None)
        if p == '/System/Info/Public':
            return self._send(200, {"ServerName": "MockJellyfin", "Id": "srv1", "Version": "10.9.0"})
        if p == '/Users/fixture/Views':
            return self._send(200, {"Items": [
                item("lib1", "Movies", "CollectionFolder", CollectionType="movies"),
                item("lib2", "Shows", "CollectionFolder", CollectionType="tvshows"),
                item("lib3", "Music", "CollectionFolder", CollectionType="music")]})
        if p == '/Users/fixture/Items/Resume':
            return self._send(200, {"Items": [
                item("m1", "item-1", "Movie", ProductionYear=2021,
                     UserData={"PlaybackPositionTicks": 1234567890, "PlayedPercentage": 42.5},
                     ImageTags={"Primary": "tagA"}, BackdropImageTags=["bdA"])]})
        if p == '/Shows/NextUp':
            return self._send(200, {"Items": [
                item("e1", "item-1", "Episode", SeriesId="s1", SeriesName="series-1",
                     ParentIndexNumber=1, IndexNumber=1, ParentThumbItemId="s1", ParentThumbImageTag="pt1")]})
        if p == '/Items/Latest':
            parent = q.get('ParentId', [''])[0]
            if parent == 'lib3':
                # 模拟 Emby 4.x：没有 /Items/Latest
                return self._send(404, {"error": "not found"})
            if parent == 'lib1':
                return self._send(200, [item("m2", "item-2", "Movie", ProductionYear=2023, ImageTags={"Primary": "tagB"})])
            return self._send(200, [
                item("e2", "item-2", "Episode", SeriesId="s1", SeriesName="series-1",
                     ParentIndexNumber=1, IndexNumber=2, SeriesPrimaryImageTag="sp1"),
                item("m-own", "item-own-primary", "Movie", ProductionYear=2024,
                     ImageTags={"Primary": "tagOwn"}, BackdropImageTags=["bdOwn"]),
                item("e-pthumb", "item-parent-thumb", "Episode", SeriesId="s1",
                     ParentIndexNumber=1, IndexNumber=3,
                     ParentThumbItemId="s1", ParentThumbImageTag="pt2"),
                item("e-pbackdrop", "item-parent-backdrop", "Episode", SeriesId="s1",
                     ParentIndexNumber=1, IndexNumber=4,
                     ParentBackdropItemId="s1", ParentBackdropImageTags=["pb1", "pb2"]),
                item("m-notags", "item-no-tags", "Movie", ProductionYear=2020),
            ])
        if p == '/Users/fixture/Items/Latest':
            return self._send(200, [item("e3", "item-3", "Episode", SeriesId="s1", ParentIndexNumber=1, IndexNumber=3)])
        if p == '/Users/fixture/Items':
            term = q.get('SearchTerm', [''])[0]
            return self._send(200, {"Items": [item("m1", "item-" + term, "Movie", ImageTags={"Primary": "tagA"})]})
        if p == '/Shows/s1/Seasons':
            return self._send(200, {"Items": [item("se1", "Season 1", "Season", SeriesId="s1")]})
        if p == '/Shows/s1/Episodes':
            return self._send(200, {"Items": [item("e1", "item-1", "Episode", SeriesId="s1", ParentIndexNumber=1, IndexNumber=1)]})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._has_test_device():
            return self._send(403, None)
        u = urlparse(self.path)
        p = u.path
        n = int(self.headers.get('Content-Length', '0') or '0')
        raw = self.rfile.read(n) if n else b''
        body = {}
        if raw:
            try:
                body = json.loads(raw)
            except Exception:
                body = {}
        if p == '/Users/AuthenticateByName':
            if body.get('Username') == 'fixture' and body.get('Pw') == 'valid':
                return self._send(200, {"User": {"Id": "fixture", "Name": "fixture"}, "AccessToken": "accepted", "ServerId": "srv1"})
            return self._send(401, {"error": "bad creds"})
        if p == '/Items/m1/PlaybackInfo':
            return self._send(200, {"MediaSources": [{
                "Id": "m1src", "Container": "mkv", "SupportsDirectPlay": False,
                "TranscodingUrl": "/videos/m1/master.m3u8?MediaSourceId=m1src&PlaySessionId=abc"}]})
        if p in ('/Sessions/Playing', '/Sessions/Playing/Progress', '/Sessions/Playing/Stopped'):
            return self._send(204, None)
        return self._send(404, {"error": "not found"})

if __name__ == '__main__':
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18096
    srv = ThreadingHTTPServer(('127.0.0.1', port), H)
    srv.serve_forever()
