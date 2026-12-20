#!/usr/bin/env python3
"""Alertmanager -> Mattermost + ntfy relay.

Receives Alertmanager webhook notifications on :8080, formats them once, and
fans out to:

  1. a Mattermost incoming webhook (audit trail), and
  2. an ntfy topic push (phone alerts). ntfy priority follows severity:
     critical -> 5 (urgent, bypasses silent mode), warning -> 3,
     resolved -> 2 (low). Alertmanager's routing already mutes warnings
     during quiet hours, so the relay only maps what it is given.

Python stdlib only; script is mounted from a ConfigMap at /app/relay.py.
"""
import base64
import json
import os
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

WEBHOOK_URL = os.environ["MATTERMOST_WEBHOOK_URL"]
RELAY_TOKEN = os.environ.get("RELAY_TOKEN", "")

NTFY_URL = os.environ["NTFY_URL"]
NTFY_TOPIC = os.environ.get("NTFY_TOPIC", "homelab-alerts")
NTFY_USER = os.environ.get("NTFY_USER", "")
NTFY_PASSWORD = os.environ.get("NTFY_PASSWORD", "")
NTFY_ACTION_URL = os.environ.get("NTFY_ACTION_URL", "")

PORT = 8080
PRIORITY_FIRING = {"critical": "5", "warning": "3"}


def summarize(payload: dict):
    """Return (text, title, priority, tags) for one Alertmanager payload."""
    status = payload.get("status", "firing")
    alerts = payload.get("alerts", [])
    firing = status == "firing"
    icon = ":rotating_light:" if firing else ":white_check_mark:"
    lines = [f"{icon} **{status.upper()}** — {len(alerts)} alert(s)", ""]
    severities = set()
    names = []
    for alert in alerts:
        labels = alert.get("labels", {})
        name = labels.get("alertname", "unknown")
        severity = labels.get("severity", "none")
        namespace = labels.get("namespace", "-")
        severities.add(severity)
        names.append(name)
        lines.append(f"• **{name}** `[{severity}]` ns=`{namespace}`")
        annotations = alert.get("annotations", {})
        summary = annotations.get("summary")
        if summary:
            lines.append(f"  > {summary}")
    text = "\n".join(lines)
    title = ", ".join(names)[:120]
    if firing:
        priority = "5" if "critical" in severities else "3"
        title = f"FIRING: {title}"
        tags = "rotating_light"
    else:
        priority = "2"
        title = f"RESOLVED: {title}"
        tags = "white_check_mark"
    return text, title, priority, tags


def post_mattermost(text: str) -> None:
    request = urllib.request.Request(
        WEBHOOK_URL,
        data=json.dumps({"text": text}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=10):
        pass


def post_ntfy(title: str, body: str, priority: str, tags: str) -> None:
    headers = {
        "Content-Type": "text/plain; charset=utf-8",
        "Title": title,
        "Priority": priority,
        "Tags": tags,
    }
    request = urllib.request.Request(
        f"{NTFY_URL}/{NTFY_TOPIC}",
        data=body.encode("utf-8"),
        headers=headers,
        method="POST",
    )
    if NTFY_USER and NTFY_PASSWORD:
        token = base64.b64encode(
            f"{NTFY_USER}:{NTFY_PASSWORD}".encode("utf-8")
        ).decode("ascii")
        request.add_header("Authorization", f"Basic {token}")
    if NTFY_ACTION_URL:
        request.add_header("X-Action", f"view, {NTFY_ACTION_URL}, true")
    with urllib.request.urlopen(request, timeout=10):
        pass


class Handler(BaseHTTPRequestHandler):
    def _send(self, code: int, body: bytes = b"") -> None:
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):  # noqa: N802
        if self.path == "/healthz":
            self._send(200, b"ok")
        else:
            self._send(404)

    def do_POST(self):  # noqa: N802
        if RELAY_TOKEN and self.headers.get("Authorization") != f"Bearer {RELAY_TOKEN}":
            self._send(401, b"unauthorized")
            return
        length = int(self.headers.get("Content-Length", 0) or 0)
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
        except Exception as exc:  # noqa: BLE001
            print(f"relay error: bad payload: {exc}")
            self._send(400, b"bad payload")
            return
        text, title, priority, tags = summarize(payload)
        failures = []
        legs = (
            ("mattermost", lambda: post_mattermost(text)),
            ("ntfy", lambda: post_ntfy(title, text, priority, tags)),
        )
        for name, fn in legs:
            try:
                fn()
            except Exception as exc:  # noqa: BLE001
                print(f"relay error: {name}: {exc}")
                failures.append(name)
        if failures:
            # Fail closed: Alertmanager retries the whole webhook. A duplicated
            # Mattermost post is preferred over a silently missed page.
            self._send(502, ("upstream error: " + ",".join(failures)).encode())
        else:
            self._send(200, b"ok")

    # BaseHTTPRequestHandler.log_message writes to stderr -> pod logs.


def main() -> None:
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"alertmanager->mattermost+ntfy relay listening on :{PORT}")
    server.serve_forever()


if __name__ == "__main__":
    main()
