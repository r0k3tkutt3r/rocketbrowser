import sys, time, http.server, socketserver, urllib.parse, os
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'www')
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(s, *a, **k): super().__init__(*a, directory=root, **k)
    def do_GET(s):
        u = urllib.parse.urlparse(s.path)
        if u.path == '/slow':
            time.sleep(float(urllib.parse.parse_qs(u.query).get('t', ['8'])[0]))
            s.send_response(200); s.send_header('Content-Type','text/html'); s.end_headers()
            s.wfile.write(b'<html><body>victim slow page</body></html>'); return
        if u.path == '/leak':
            print('LEAK on %s: %s' % (s.headers.get('Host'), urllib.parse.unquote(u.query)), flush=True)
            s.send_response(204); s.end_headers(); return
        return super().do_GET()
    def log_message(s, *a): pass
class T(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
T((sys.argv[1], int(sys.argv[2])), H).serve_forever()
