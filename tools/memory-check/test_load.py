"""load.py must fetch the slot paths of the manifests, which are relative to the manifest (`python3 test_load.py`)."""
import json
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PAGES = {
    "/v1/radar/latest.json": json.dumps({"slots": [{"path": "R/a.webp"}]}).encode(),
    "/v1/layers/radar_eu/latest.json": json.dumps({"slots": [{"path": "R/b.webp"}]}).encode(),
    "/v1/radar/R/a.webp": b"radar-picture",
    "/v1/layers/radar_eu/R/b.webp": b"layer",
}


class Stub(BaseHTTPRequestHandler):
    def do_GET(self):
        body = PAGES.get(self.path)
        if body is None:
            return self.send_error(404)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Stub)
threading.Thread(target=server.serve_forever, daemon=True).start()
with tempfile.TemporaryDirectory() as directory:
    picture = Path(directory) / "radar.webp"
    output = subprocess.run(
        [sys.executable, str(Path(__file__).with_name("load.py")), f"http://127.0.0.1:{server.server_port}", "radar_eu", str(picture)],
        capture_output=True, text=True)
    assert output.returncode == 0, output.stderr
    assert output.stdout.split()[0] == "2", output.stdout
    assert picture.read_bytes() == b"radar-picture"
server.shutdown()
print("ok")
