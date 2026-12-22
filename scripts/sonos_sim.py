#!/usr/bin/env python3
"""Simulated Sonos speaker for testing `pauseSonosRoom` without real speakers.

    scripts/sonos_sim.py [room] [port]      (default: "Sim Room" 14000)

Advertises itself over Bonjour like a real speaker, starts out PLAYING and
prints every request with a timestamp. Ctrl-C stops it.
"""
import html
import re
import signal
import socket
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOM = sys.argv[1] if len(sys.argv) > 1 else "Sim Room"
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 14000


def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 9))  # no packet is sent; this only picks the interface
        return s.getsockname()[0]
    finally:
        s.close()


LOCATION = f"http://{lan_ip()}:{PORT}/xml/device_description.xml"
state = "PLAYING"


class Speaker(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        global state
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        action = re.sub(r'.*#|"', "", self.headers.get("SOAPACTION", ""))
        status, body = 200, ""
        if action == "GetZoneGroupState":
            inner = (f'<ZoneGroupState><ZoneGroups><ZoneGroup Coordinator="SIM"><ZoneGroupMember UUID="SIM" '
                     f'Location="{LOCATION}" ZoneName="{html.escape(ROOM)}"/></ZoneGroup></ZoneGroups></ZoneGroupState>')
            body = f"<ZoneGroupState>{html.escape(inner)}</ZoneGroupState>"
        elif action == "GetTransportInfo":
            body = f"<CurrentTransportState>{state}</CurrentTransportState>"
        elif action in ("Play", "Pause"):
            state = "PLAYING" if action == "Play" else "PAUSED_PLAYBACK"
        else:
            status, body = 500, "<errorCode>401</errorCode>"
        out = ('<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
               f"{body}</s:Body></s:Envelope>").encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
        print(f"{time.time():.3f} {action} -> {state}", flush=True)

    def log_message(self, *args):
        pass


signal.signal(signal.SIGINT, signal.default_int_handler)
signal.signal(signal.SIGTERM, signal.default_int_handler)
advert = subprocess.Popen(["dns-sd", "-R", f"SIM@{ROOM}", "_sonos._tcp", "local", str(PORT), f"location={LOCATION}"],
                          stdout=subprocess.DEVNULL)
print(f"simulating {ROOM!r} on port {PORT}", flush=True)
try:
    ThreadingHTTPServer(("", PORT), Speaker).serve_forever()
except KeyboardInterrupt:
    pass
finally:
    advert.terminate()
