# A SOCKS5 "proxy" that serves every tunnelled connection itself, so WebKit can load
# http://victim.localhost/ and http://evil.example/ on default ports, all on loopback.
import sys, struct, time, urllib.parse, os, http.server, socketserver
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'www')

class H(http.server.SimpleHTTPRequestHandler):
    def __init__(s, *a, **k): super().__init__(*a, directory=root, **k)
    def setup(s):
        super().setup()
        r, w = s.rfile, s.wfile
        ver, n = r.read(2); r.read(n); w.write(b'\x05\x00'); w.flush()
        ver, cmd, _, atyp = r.read(4)
        if atyp == 3: host = r.read(r.read(1)[0]).decode()
        elif atyp == 1: host = '.'.join(map(str, r.read(4)))
        else: host = r.read(16).hex()
        port = struct.unpack('>H', r.read(2))[0]
        w.write(b'\x05\x00\x00\x01\x7f\x00\x00\x01' + struct.pack('>H', port)); w.flush()
    def do_GET(s):
        u = urllib.parse.urlparse(s.path)
        if u.path == '/slow':
            time.sleep(float(urllib.parse.parse_qs(u.query).get('t', ['8'])[0]))
            s.send_response(200); s.send_header('Content-Type', 'text/html'); s.end_headers()
            s.wfile.write(b'<html><body>victim slow page</body></html>'); return
        if u.path == '/leak':
            print('LEAK on %s: %s' % (s.headers.get('Host'), urllib.parse.unquote(u.query)), flush=True)
            s.send_response(204); s.end_headers(); return
        return super().do_GET()
    def log_message(s, *a): print('GET', s.headers.get('Host'), s.path, flush=True)

class T(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True; allow_reuse_address = True
T(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
