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

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def respond(self, body, mime, *, delay=0):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if delay:
            self.wfile.write(body[:1])
            self.wfile.flush()
            sleep(delay)
            body = body[1:]
        self.wfile.write(body)

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/foryou":
            scenario = parse_qs(url.query)["test"][0]
            xhr = """
                const request = new XMLHttpRequest();
                request.open('GET', endpoint);
                request.onload = resolve;
                request.send();
            """
            scripts = {
                "waitForXHR": f"const endpoint = '/videos'; const resolve = render; {xhr}",
                "resumedBetweenRequests": f"""
                    const load = endpoint => new Promise(resolve => {{ {xhr} }});
                    load('/videos').then(() => {{
                        document.documentElement.dataset.awaitingSecond = 'yes';
                        return load('/videos');
                    }}).then(render);
                """,
                "waitForStream": """
                    (async () => {
                        const response = await fetch('/videos');
                        const reader = response.body.getReader();
                        await reader.read();
                        await new Promise(resolve => setTimeout(resolve, 750));
                        while (!(await reader.read()).done) {}
                        render();
                    })();
                """,
                "waitForStreamIterator": """
                    (async () => {
                        const response = await fetch('/videos');
                        if (typeof response.body[Symbol.asyncIterator] === 'function') {
                            for await (const chunk of response.body) {
                                await new Promise(resolve => setTimeout(resolve, 650));
                            }
                        } else {
                            const reader = response.body.getReader();
                            while (!(await reader.read()).done) {}
                        }
                        render();
                    })();
                """,
            }
            request = scripts.get(scenario, "fetch('/videos').then(response => response.json()).then(render);")
            html = f"""<!doctype html><html><body><div id="feed"></div><script>
                function render() {{
                    document.querySelector('#feed').innerHTML = '<video width="320" height="180"></video>';
                }}
                addEventListener('load', () => {{ {request} }});
                </script></body></html>"""
            self.respond(html.encode(), "text/html; charset=utf-8")
        elif url.path == "/videos":
            self.respond(b'{"loaded":true}', "application/json", delay=1.2)
        else:
            self.send_error(404)


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
