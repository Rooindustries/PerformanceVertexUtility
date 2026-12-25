import argparse
import functools
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import time
from urllib.parse import urlsplit

parser = argparse.ArgumentParser()
parser.add_argument("--directory", required=True)
parser.add_argument("--delay", type=float, default=25)
parser.add_argument("--feed-path", default="/ota-e2e/beta.json")
parser.add_argument("--fault", choices=["slow-feed", "http-error", "disconnect", "stall-installer", "slow-installer"], default="slow-feed")
parser.add_argument("--duration", type=float, default=1380)
args = parser.parse_args()


class DelayedFeed(SimpleHTTPRequestHandler):
    def do_GET(self):
        path = urlsplit(self.path).path
        if args.fault == "slow-feed" and path == args.feed_path:
            time.sleep(args.delay)
        elif path.endswith(".exe") and args.fault == "http-error":
            self.send_error(503, "Fixture installer is unavailable")
            return
        elif path.endswith(".exe") and args.fault in ("disconnect", "stall-installer"):
            self.send_response(200)
            self.send_header("Content-Length", str(Path(self.translate_path(path)).stat().st_size))
            self.end_headers()
            if args.fault == "stall-installer":
                time.sleep(1250)
            else:
                self.wfile.write(b"fixture transport failure")
                self.wfile.flush()
                self.connection.shutdown(2)
            return
        try:
            super().do_GET()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def copyfile(self, source, outputfile):
        if args.fault != "slow-installer" or not urlsplit(self.path).path.endswith(".exe"):
            super().copyfile(source, outputfile)
            return
        size = os.fstat(source.fileno()).st_size
        while chunk := source.read(16384):
            outputfile.write(chunk)
            time.sleep(args.duration * len(chunk) / size)


ThreadingHTTPServer(("127.0.0.1", 13684), functools.partial(DelayedFeed, directory=args.directory)).serve_forever()
