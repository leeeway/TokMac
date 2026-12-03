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
            worker = """
                const readInWorker = onDone => {
                    const worker = new Worker('/stream-worker.js');
                    worker.onmessage = event => {
                        if (event.data === 'done') {
                            worker.terminate();
                            onDone();
                        }
                    };
                };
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
                "resumePipe": """
                    (async () => {
                        const response = await fetch('/chunks');
                        let chunks = 0;
                        const sink = Object.freeze({
                            write() {
                                if (this !== sink) throw new Error('Sink receiver changed');
                                document.documentElement.dataset.pipeChunks = ++chunks;
                            }
                        });
                        await response.body.pipeTo(new WritableStream(sink));
                        render();
                    })();
                """,
                "waitForWorkerStream": worker + "readInWorker(render);",
                "stopAfterWorkerEnds": worker + "readInWorker(() => {});",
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
        elif url.path == "/stream-worker.js":
            self.respond(b"""
                (async () => {
                    const response = await fetch('/chunks');
                    const reader = response.body.getReader();
                    while (!(await reader.read()).done) {}
                    postMessage('done');
                })();
                """, "text/javascript")
        elif url.path == "/chunks":
            chunk = b"x" * 1024
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(3 * len(chunk)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            for index in range(3):
                if index:
                    sleep(0.9)
                self.wfile.write(chunk)
                self.wfile.flush()
        else:
            self.send_error(404)


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
