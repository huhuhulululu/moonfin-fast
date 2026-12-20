import json, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

import os
LOG = open(os.environ.get('MOCK_LOG', '/tmp/mock_jellyfin_requests.log'), 'w')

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

    def _log(self):
        LOG.write(json.dumps({"method": self.command, "path": self.path,
                              "auth": self.headers.get('Authorization', '')}) + "\n")
        LOG.flush()

    def do_GET(self):
        self._log()
        u = urlparse(self.path)
        p = u.path
        q = parse_qs(u.query)
        if p == '/System/Info/Public':
            return self._send(200, {"ServerName": "MockJellyfin", "Id": "srv1", "Version": "10.9.0"})
        if p == '/Users/u1/Views':
            return self._send(200, {"Items": [
                item("lib1", "Movies", "CollectionFolder", CollectionType="movies"),
                item("lib2", "Shows", "CollectionFolder", CollectionType="tvshows"),
                item("lib3", "Music", "CollectionFolder", CollectionType="music")]})
        if p == '/Users/u1/Items/Resume':
            return self._send(200, {"Items": [
                item("m1", "Dune", "Movie", ProductionYear=2021,
                     UserData={"PlaybackPositionTicks": 1234567890, "PlayedPercentage": 42.5},
                     ImageTags={"Primary": "tagA"}, BackdropImageTags=["bdA"])]})
        if p == '/Shows/NextUp':
            return self._send(200, {"Items": [
                item("e1", "Pilot", "Episode", SeriesId="s1", SeriesName="Severance",
                     ParentIndexNumber=1, IndexNumber=1, ParentThumbItemId="s1", ParentThumbImageTag="pt1")]})
        if p == '/Items/Latest':
            parent = q.get('ParentId', [''])[0]
            if parent == 'lib3':
                # 模拟 Emby 4.x：没有 /Items/Latest
                return self._send(404, {"error": "not found"})
            if parent == 'lib1':
                return self._send(200, [item("m2", "Oppenheimer", "Movie", ProductionYear=2023, ImageTags={"Primary": "tagB"})])
            return self._send(200, [item("e2", "Ep2", "Episode", SeriesId="s1", ParentIndexNumber=1, IndexNumber=2)])
        if p == '/Users/u1/Items/Latest':
            return self._send(200, [item("e3", "EmbyLatest", "Episode", SeriesId="s1", ParentIndexNumber=1, IndexNumber=3)])
        if p == '/Users/u1/Items':
            term = q.get('SearchTerm', [''])[0]
            return self._send(200, {"Items": [item("m1", "Dune " + term, "Movie", ImageTags={"Primary": "tagA"})]})
        if p == '/Shows/s1/Seasons':
            return self._send(200, {"Items": [item("se1", "Season 1", "Season", SeriesId="s1")]})
        if p == '/Shows/s1/Episodes':
            return self._send(200, {"Items": [item("e1", "Pilot", "Episode", SeriesId="s1", ParentIndexNumber=1, IndexNumber=1)]})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        self._log()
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
            if body.get('Username') == 'alice' and body.get('Pw') == 'secret':
                return self._send(200, {"User": {"Id": "u1", "Name": "alice"}, "AccessToken": "tok123", "ServerId": "srv1"})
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
