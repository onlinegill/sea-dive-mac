#!/usr/bin/env python3
"""Capture the public GitHub logo in a new, isolated Safari automation window."""

import base64
import http.client
import json
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time
from urllib.parse import quote


class Unavailable(Exception):
    pass


# Only mark the visible header logo on the signed-out homepage. The same icon
# also appears in the footer. Recheck the geometry after painting and capture.
MARK = r"""
if (location.href !== 'https://github.com/' ||
    !document.body?.classList.contains('logged-out') ||
    document.readyState !== 'complete' || document.fonts.status !== 'loaded')
    return false;
const title = document.querySelector('main h1');
if (!title?.getBoundingClientRect().height) return false;
for (let layer = title; layer; layer = layer.parentElement) {
    const css = getComputedStyle(layer);
    if (css.visibility !== 'visible' || Number(css.opacity) < .95) return false;
}
const logos = Array.from(document.querySelectorAll(
    'header a[href="/"] svg.octicon-mark-github'
)).filter(svg => {
    const r = svg.getBoundingClientRect();
    const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
    return r.width >= 16 && r.height >= 16 && r.y >= 0 && r.y < 240 &&
        svg.closest('a').contains(hit);
});
if (logos.length !== 1) return false;
const r = logos[0].getBoundingClientRect();
const size = Math.ceil(Math.max(r.width, r.height)) + 22;
const x = Math.round(r.x + (r.width - size) / 2);
const y = Math.round(r.y + (r.height - size) / 2);
if (x < 0 || y < 0 || x + size > innerWidth || y + size > innerHeight) return false;
let ring = document.getElementById('sea-dive-logo-cue');
if (arguments[0]) {
    if (!ring) return false;
    const b = ring.getBoundingClientRect();
    return b.x === x && b.y === y && b.width === size && b.height === size;
}
if (!ring) {
    ring = document.createElement('div');
    ring.id = 'sea-dive-logo-cue';
    ring.setAttribute('aria-hidden', 'true');
    document.body.appendChild(ring);
}
Object.assign(ring.style, {
    position: 'fixed', zIndex: '2147483647', pointerEvents: 'none',
    left: x + 'px', top: y + 'px', width: size + 'px', height: size + 'px',
    borderRadius: '50%', boxSizing: 'border-box', border: '3px solid #48f1b9',
    boxShadow: '0 0 0 1px #125c4ccc, 0 0 0 5px #24eab032, 0 0 20px #09dc9999,' +
               'inset 0 0 0 1px #125c4caa, inset 0 0 9px #10daa84a'
});
return true;
"""


def capture(port, driver):
    def request(method, route, body=None, timeout=20):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        try:
            data = json.dumps(body).encode() if body is not None else None
            conn.request(method, route, data, {"Content-Type": "application/json"})
            response = conn.getresponse()
            if response.status != 200:
                if route == "/session":
                    raise Unavailable("Safari could not start an isolated session. Check Remote Automation and session availability.")
                raise Unavailable("Safari could not complete the public page capture.")
            return json.load(response)["value"]
        finally:
            conn.close()

    session = None
    try:
        for _ in range(50):
            if driver.poll() is not None:
                details = driver.stderr.read(4096).decode("utf-8", "replace").lower()
                if "enable" in details or "remote automation" in details or "authoriz" in details:
                    raise Unavailable("SafariDriver needs user authorization. No settings changed.")
                if "usage:" in details:
                    raise Unavailable("This SafariDriver rejected the port option.")
                raise Unavailable(f"SafariDriver exited with status {driver.returncode}.")
            try:
                request("GET", "/status", timeout=1)
                break
            except ConnectionRefusedError:
                time.sleep(0.1)
        else:
            raise Unavailable("SafariDriver did not become ready.")
        created = request("POST", "/session", {
            "capabilities": {"alwaysMatch": {"browserName": "safari", "pageLoadStrategy": "eager"}}
        })
        session = "/session/" + quote(created["sessionId"], safe="")
        request("POST", session + "/url", {"url": "https://github.com/"})

        def mark(verify):
            return request("POST", session + "/execute/sync", {"script": MARK, "args": [verify]})

        for _ in range(45):
            time.sleep(0.25)
            if not mark(False):
                continue
            time.sleep(0.45)
            if not mark(True):
                continue
            raw = request("GET", session + "/screenshot")
            if mark(True):
                image = base64.b64decode(raw)
                if image.startswith(b"\x89PNG\r\n\x1a\n") and image.endswith(b"IEND\xaeB`\x82"):
                    return image
                raise Unavailable("Safari returned an invalid PNG.")
        raise Unavailable("Could not verify a visible GitHub logo on the signed-out homepage.")
    finally:
        signal.alarm(0)
        if session:
            request("DELETE", session, timeout=2)


def run(output):
    executable = Path("/usr/bin/safaridriver")
    if not executable.is_file():
        raise Unavailable("The Safari automation driver is unavailable on this host.")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    driver = subprocess.Popen([str(executable), "-p", str(port)], stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        def expired(*_):
            raise Unavailable("Safari capture timed out.")

        signal.signal(signal.SIGALRM, expired)
        signal.alarm(48)
        image = capture(port, driver)
    finally:
        driver.terminate()
        try:
            driver.wait(timeout=1)
        except subprocess.TimeoutExpired:
            driver.kill()
            driver.wait(timeout=1)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(image)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: python3 mac/Fixtures/SafariScreenshot.py <output.png>")
    try:
        run(Path(sys.argv[1]))
    except Unavailable as error:
        sys.exit(str(error))
    except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException, subprocess.SubprocessError):
        sys.exit("Safari automation or screenshot export was unavailable.")
