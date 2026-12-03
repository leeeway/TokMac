"""Loopback fixture for requests that outlive WebKit's document load."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys
from time import sleep
from urllib.parse import parse_qs, urlsplit


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def respond(self, body, mime, *, delay_body=False):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if delay_body:
            self.wfile.write(body[:1])
            self.wfile.flush()
            sleep(1.2)
            body = body[1:]
        self.wfile.write(body)

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/foryou":
            xhr = parse_qs(url.query).get("test") == ["waitForXHR"]
            request = """
                const request = new XMLHttpRequest();
                request.open('GET', '/videos');
                request.addEventListener('load', render);
                request.send();
            """ if xhr else """
                fetch('/videos').then(response => response.json()).then(render);
            """
            html = f"""<!doctype html><html><body><div id="feed"></div><script>
                function render() {{
                    document.querySelector('#feed').innerHTML = '<video width="320" height="180"></video>';
                }}
                addEventListener('load', () => {{ {request} }});
                </script></body></html>"""
            self.respond(html.encode(), "text/html; charset=utf-8")
        elif url.path == "/videos":
            try:
                self.respond(b'{"loaded":true}', "application/json", delay_body=True)
            except (BrokenPipeError, ConnectionResetError):
                pass
        else:
            self.send_error(404)


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
