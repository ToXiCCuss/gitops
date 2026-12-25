"""Answers like Vault and notes every request with the command lines of all processes at that moment."""
import glob
import json
from http.server import BaseHTTPRequestHandler, HTTPServer

LOG_FILE = "/tmp/vault-requests.jsonl"
PORT = 8200


def command_lines():
    lines = []
    for path in glob.glob("/proc/[0-9]*/cmdline"):
        try:
            with open(path, "rb") as file:
                lines.append(file.read().replace(b"\0", b" ").decode(errors="replace"))
        except OSError:
            pass  # the process has ended in the meantime
    return "\n".join(lines)


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        entry = {"path": self.path, "body": json.loads(body), "token": self.headers.get("X-Vault-Token"), "processes": command_lines()}
        with open(LOG_FILE, "a", encoding="utf-8") as file:
            file.write(json.dumps(entry) + "\n")
        answer = json.dumps({"auth": {"client_token": "stub-token"}, "data": {"version": 1}}).encode()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(answer)

    def log_message(self, *arguments):
        pass


HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
