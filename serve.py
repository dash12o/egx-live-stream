#!/usr/bin/env python3
"""Serve the TV board locally and proxy the board API.

The board API (/api/tick, /api/live, /api/depthcache) answers only on its own
origin, so a page opened from anywhere else cannot read it. This serves the TV
page and forwards /api/* to the board origin server-side, which keeps the page
same-origin with its data.

    python3 serve.py            # http://127.0.0.1:8765/
"""
import http.server, socketserver, urllib.request, urllib.error, os, sys

ORIGIN = 'https://egx-pulse.pages.dev'
WORKER = 'https://egx-trades-test.anasimportant967.workers.dev'
PORT = int(os.environ.get('PORT', '8765'))
ROOT = os.path.dirname(os.path.abspath(__file__))
UA = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131 Safari/537.36'


class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=ROOT, **kw)

    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        if self.path.startswith('/api/'):
            return self.proxy()
        if self.path == '/' or self.path.startswith('/?'):
            nxt = 'board-tv.next.html' if os.path.exists(os.path.join(ROOT, 'board-tv.next.html')) else 'board-tv.html'
            self.path = '/' + nxt + (self.path[1:] if self.path.startswith('/?') else '')
        return super().do_GET()

    def proxy(self):
        if self.path.startswith('/api/shares') or self.path.startswith('/api/trades'):
            url = WORKER + self.path
        else:
            url = ORIGIN + self.path
        req = urllib.request.Request(url, headers={'User-Agent': UA})
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                body = r.read()
                self.send_response(r.status)
                self.send_header('Content-Type', r.headers.get('Content-Type', 'application/json'))
                self.send_header('Cache-Control', 'no-store')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        except urllib.error.HTTPError as e:
            body = e.read()
            self.send_response(e.code)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except Exception:
            self.send_response(502)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"proxy"}')


class S(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


if __name__ == '__main__':
    with S(('127.0.0.1', PORT), H) as httpd:
        print('serving on http://127.0.0.1:%d/' % PORT, flush=True)
        httpd.serve_forever()
