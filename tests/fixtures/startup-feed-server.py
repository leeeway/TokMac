"""Loopback fixture for requests that outlive WebKit's document load."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from itertools import count
import json
from pathlib import Path
from socketserver import TCPServer
import sys
from threading import Event
from time import sleep
from urllib.parse import parse_qs, urlsplit

parallel_worker_tests = ("parallelWorkerReads", "workerStartsOwnRead", "workerDuplicateCompletion",
                         "autonomousWorkerDuplicateDone")
worker_same_count_tests = ("workerReusesSameByteCount", "workerReusesIdBeforeDone", "workerReusesIdBeforeFirstProgress",
                           "workerQueuesSameIdTwice")
worker_progress_tests = ("workerProgressByJob", "workerReusesJobId", *worker_same_count_tests)
stream_gates = {scenario: (Event(), Event())
                for scenario in ("resumedBetweenRequests", "resumePipe", "waitForWorkerStream",
                                 *parallel_worker_tests, *worker_progress_tests)}
worker_retry_loads = {
    scenario: count() for scenario in ("manualRetryAfterWorkerCloses", "silentWorkerExit", "workerHeartbeatAfterClose")
}
feed_photo = """<article><img width="320" height="180"
    src="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='1' height='1'/%3E"></article>"""


class LoopbackHTTPServer(ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer normally resolves a hostname here. The numeric loopback
        # address is sufficient, and a CI runner's DNS must not delay startup.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address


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
                const readInWorker = (test, onDone) => {
                    const earlyDispatch = test === 'workerReusesIdBeforeDone';
                    const queuedTwice = test === 'workerQueuesSameIdTwice';
                    const beforeFirstProgress = test === 'workerReusesIdBeforeFirstProgress' || queuedTwice;
                    const sameByteCount = earlyDispatch || beforeFirstProgress || test === 'workerReusesSameByteCount';
                    const worker = new Worker('/stream-worker.js?test=' + test);
                    if (beforeFirstProgress) worker.postMessage({job: 'fast'});
                    if (queuedTwice) worker.postMessage({job: 'fast'});
                    worker.onmessage = event => {
                        if (sameByteCount && event.data?.phase === 'fast') {
                            if (!beforeFirstProgress && event.data.type === (earlyDispatch ? 'progress' : 'done')) {
                                worker.postMessage({job: 'fast'});
                            }
                            if (event.data.type === 'done') document.documentElement.dataset.firstJobFinished = 'true';
                            return;
                        }
                        if (event.data?.phase === 'fast') return;
                        if (event.data === 'done' || event.data?.type === 'done') {
                            if (test === 'stopAfterWorkerEnds') worker.terminate();
                            document.documentElement.dataset.workerFinished = 'true';
                            onDone();
                        } else if (event.data?.type === 'progress') {
                            document.documentElement.dataset.receivedBytes = event.data.loaded;
                        }
                    };
                    if (test === 'workerProgressByJob' || test === 'workerReusesJobId') worker.postMessage('slow');
                };
            """
            parallel_worker = """
                const readTogether = test => {
                    const worker = new Worker('/stream-worker.js?test=' + test);
                    const completedJobs = new Set();
                    worker.onmessage = ({data}) => {
                        if (data?.type !== 'done') return;
                        completedJobs.add(data.job);
                        document.documentElement.dataset.completedJobs = completedJobs.size;
                        if (completedJobs.size === 2) render();
                    };
                    if (test === 'parallelWorkerReads') worker.postMessage('/gated-stream?test=' + test);
                    if (test !== 'autonomousWorkerDuplicateDone') worker.postMessage('/fast-worker-response');
                };
            """
            scripts = {
                "waitForXHR": f"const endpoint = '/videos'; const resolve = render; {xhr}",
                "resumedBetweenRequests": f"""
                    const load = endpoint => new Promise(resolve => {{ {xhr} }});
                    load('/videos').then(() => {{
                        const request = new XMLHttpRequest();
                        request.open('GET', '/gated-stream?test=resumedBetweenRequests');
                        request.onprogress = event => {{
                            document.documentElement.dataset.receivedBytes = event.loaded;
                        }};
                        request.onload = render;
                        request.send();
                    }});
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
                        const response = await fetch('/gated-stream?test=resumePipe');
                        let chunks = 0;
                        const sink = Object.freeze({
                            write(data) {
                                if (this !== sink) throw new Error('Sink receiver changed');
                                chunks += data.byteLength;
                                document.documentElement.dataset.receivedBytes = chunks;
                            }
                        });
                        await response.body.pipeTo(new WritableStream(sink));
                        render();
                    })();
                """,
                "waitForWorkerStream": worker + "readInWorker('waitForWorkerStream', render);",
                "workerProgressByJob": worker + "readInWorker('workerProgressByJob', render);",
                "workerReusesJobId": worker + "readInWorker('workerReusesJobId', render);",
                "workerReusesSameByteCount": worker + "readInWorker('workerReusesSameByteCount', render);",
                "workerReusesIdBeforeDone": worker + "readInWorker('workerReusesIdBeforeDone', render);",
                "workerReusesIdBeforeFirstProgress": worker + "readInWorker('workerReusesIdBeforeFirstProgress', render);",
                "workerQueuesSameIdTwice": worker + "readInWorker('workerQueuesSameIdTwice', render);",
                "stopAfterWorkerEnds": worker + "readInWorker('stopAfterWorkerEnds', () => {});",
                "manualRetryAfterWorkerCloses": worker + "readInWorker('manualRetryAfterWorkerCloses', () => {});",
                "silentWorkerExit": "new Worker('/stream-worker.js?test=silentWorkerExit');",
                "parallelWorkerReads": parallel_worker + "readTogether('parallelWorkerReads');",
                "workerStartsOwnRead": parallel_worker + "readTogether('workerStartsOwnRead');",
                "workerDuplicateCompletion": parallel_worker + "readTogether('workerDuplicateCompletion');",
                "autonomousWorkerDuplicateDone": parallel_worker + "readTogether('autonomousWorkerDuplicateDone');",
                "workerHeartbeatAfterClose": """
                    new Worker('/stream-worker.js?test=silentWorkerExit');
                    const worker = new Worker('/stream-worker.js?test=heartbeat');
                    let heartbeats = 0;
                    worker.onmessage = () => document.documentElement.dataset.heartbeats = ++heartbeats;
                """,
            }
            if scenario in worker_retry_loads and next(worker_retry_loads[scenario]):
                self.respond(feed_photo.encode(), "text/html; charset=utf-8")
                return
            request = scripts.get(scenario, "fetch('/videos').then(response => response.json()).then(render);")
            content = feed_photo if scenario in parallel_worker_tests else '<video width="320" height="180"></video>'
            html = f"""<!doctype html><html><body><div id="feed"></div><script>
                function render() {{
                    document.querySelector('#feed').innerHTML = {json.dumps(content)};
                }}
                addEventListener('load', () => {{ {request} }});
                </script></body></html>"""
            self.respond(html.encode(), "text/html; charset=utf-8")
        elif url.path == "/videos":
            self.respond(b'{"loaded":true}', "application/json", delay=1.2)
        elif url.path == "/gated-stream":
            scenario = parse_qs(url.query)["test"][0]
            middle, finish = stream_gates[scenario]
            chunk = b"x" * 65536
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(3 * len(chunk)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            gates = (middle, finish, None) if scenario in worker_same_count_tests else (None, middle, finish)
            for gate in gates:
                if gate is not None and not gate.wait(timeout=15):
                    self.close_connection = True
                    return
                self.wfile.write(chunk)
                self.wfile.flush()
        elif url.path == "/release-stream":
            args = parse_qs(url.query)
            stream_gates[args["test"][0]][int(args["gate"][0])].set()
            self.respond(b"", "text/plain")
        elif url.path == "/stream-worker.js":
            test = parse_qs(url.query)["test"][0]
            if test == "silentWorkerExit":
                self.respond(b"close();", "text/javascript")
                return
            if test == "manualRetryAfterWorkerCloses":
                self.respond(b"postMessage('done'); close();", "text/javascript")
                return
            if test == "heartbeat":
                self.respond(b"""
                    let sequence = 0;
                    setInterval(() => {
                        postMessage({type: 'heartbeat', sequence: ++sequence});
                        postMessage(sequence);
                        postMessage({type: 'progress', loaded: 1});
                    }, 170);
                    """, "text/javascript")
                return
            if test in parallel_worker_tests:
                self.respond(b"""
                    const test = new URLSearchParams(location.search).get('test');
                    const read = async endpoint => {
                        const response = await fetch(endpoint);
                        await response.arrayBuffer();
                        const job = endpoint === '/fast-worker-response' ? 'fast' : 'slow';
                        const done = {type: 'done', job};
                        if (test === 'autonomousWorkerDuplicateDone' && job === 'fast') {
                            postMessage('done');
                            postMessage('done');
                        }
                        postMessage(done);
                        if (test === 'workerDuplicateCompletion' && job === 'fast') {
                            postMessage(done);
                            postMessage('done');
                            postMessage('done');
                        }
                    };
                    if (test !== 'parallelWorkerReads') read('/gated-stream?test=' + test);
                    if (test === 'autonomousWorkerDuplicateDone') read('/fast-worker-response');
                    addEventListener('message', ({data}) => read(data));
                    """, "text/javascript")
                return
            if test in worker_progress_tests:
                self.respond(b"""
                    const test = new URLSearchParams(location.search).get('test');
                    const sameByteCount = test !== 'workerProgressByJob' && test !== 'workerReusesJobId';
                    const slowJob = test === 'workerProgressByJob' ? 'slow' : 'fast';
                    const readFast = async () => {
                        const response = await fetch(sameByteCount ? '/matching-worker-response' : '/large-worker-response');
                        const data = await response.arrayBuffer();
                        postMessage({type: 'progress', job: 'fast', phase: 'fast', loaded: data.byteLength});
                        const done = {type: 'done', job: 'fast', phase: 'fast'};
                        postMessage(done);
                        if (test === 'workerQueuesSameIdTwice') postMessage(done);
                    };
                    const fast = readFast();
                    let queue = fast;
                    let dispatches = 0;
                    addEventListener('message', async () => {
                        if (test === 'workerQueuesSameIdTwice' && ++dispatches === 1) {
                            queue = queue.then(readFast);
                            return;
                        }
                        await queue;
                        const response = await fetch('/gated-stream?test=' + test);
                        const reader = response.body.getReader();
                        let loaded = 0;
                        for (let chunk; !(chunk = await reader.read()).done;) {
                            loaded += chunk.value.byteLength;
                            if (!sameByteCount || loaded >= 65536) {
                                postMessage({type: 'progress', job: slowJob, phase: 'slow', loaded});
                            }
                        }
                        postMessage({type: 'done', job: slowJob, phase: 'slow'});
                    });
                    """, "text/javascript")
                return
            self.respond(b"""
                (async () => {
                    const test = new URLSearchParams(location.search).get('test');
                    const endpoint = test === 'waitForWorkerStream' ? '/gated-stream?test=' + test : '/chunks';
                    const response = await fetch(endpoint);
                    const reader = response.body.getReader();
                    let received = 0;
                    for (let chunk; !(chunk = await reader.read()).done;) {
                        received += chunk.value.byteLength;
                        if (test === 'waitForWorkerStream') postMessage({type: 'progress', loaded: received});
                    }
                    postMessage('done');
                    if (test !== 'stopAfterWorkerEnds') close();
                })();
                """, "text/javascript")
        elif url.path == "/fast-worker-response":
            self.respond(b"Complete", "text/plain")
        elif url.path == "/large-worker-response":
            self.respond(b"x" * 262144, "application/octet-stream")
        elif url.path == "/matching-worker-response":
            self.respond(b"x" * 65536, "application/octet-stream")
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


with LoopbackHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()
