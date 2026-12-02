"""Collect Nginx API timing samples and probe the inventory service for Prometheus."""

import json
import math
import re
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from socketserver import BaseRequestHandler, UDPServer
from threading import Lock, Thread
from urllib.error import URLError
from urllib.request import urlopen


# Docker uses IPv4 on the app network. A failover log can contain several addresses.
API_ADDRESS = re.compile(r"(?<![\d.])((?:\d{1,3}\.){3}\d{1,3}):9000\b")
BUCKETS = (0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10)
MAX_REPLICA_LABELS = 64


class Metrics:
    def __init__(self):
        self.lock = Lock()
        self.requests = Counter()
        self.replicas = Counter()
        self.buckets = Counter()
        self.duration = 0.0
        self.invalid = 0

    def observe(self, packet):
        try:
            data = json.loads(packet[packet.index(b"{"):])
            status = data["status"]
            duration = data["duration_s"]
            upstream = data["upstream"]
            if type(status) is not int or not 100 <= status <= 599:
                raise ValueError("invalid status")
            if type(duration) not in (int, float) or not math.isfinite(duration) or duration < 0:
                raise ValueError("invalid duration")
            matches = API_ADDRESS.findall(upstream)
        except (ValueError, TypeError, KeyError, OverflowError):
            with self.lock:
                self.invalid += 1
            return

        with self.lock:
            self.requests[status // 100] += 1
            if matches:
                replica = matches[-1]
                if replica not in self.replicas and len(self.replicas) >= MAX_REPLICA_LABELS:
                    replica = "other"
                self.replicas[replica] += 1
            self.duration += duration
            for bound in BUCKETS:
                if duration <= bound:
                    self.buckets[bound] += 1

    def exposition(self, inventory_up):
        with self.lock:
            count = self.requests.total()
            lines = [
                "# HELP ecommerce_http_requests_total Total HTTP responses observed at Nginx.",
                "# TYPE ecommerce_http_requests_total counter",
                *(
                    f'ecommerce_http_requests_total{{status_class="{code}xx"}} {self.requests[code]}'
                    for code in range(1, 6)
                ),
                "# HELP ecommerce_api_replica_requests_total Total HTTP requests attributed to each final API upstream.",
                "# TYPE ecommerce_api_replica_requests_total counter",
                *(
                    f'ecommerce_api_replica_requests_total{{replica="{replica}"}} {total}'
                    for replica, total in sorted(self.replicas.items())
                ),
                "# HELP ecommerce_http_request_duration_seconds End-to-end API response time observed at Nginx.",
                "# TYPE ecommerce_http_request_duration_seconds histogram",
                *(
                    f'ecommerce_http_request_duration_seconds_bucket{{le="{bound:g}"}} {self.buckets[bound]}'
                    for bound in BUCKETS
                ),
                f'ecommerce_http_request_duration_seconds_bucket{{le="+Inf"}} {count}',
                f"ecommerce_http_request_duration_seconds_count {count}",
                f"ecommerce_http_request_duration_seconds_sum {self.duration}",
                "# HELP ecommerce_metrics_invalid_samples_total Total rejected monitoring samples.",
                "# TYPE ecommerce_metrics_invalid_samples_total counter",
                f"ecommerce_metrics_invalid_samples_total {self.invalid}",
                "# HELP ecommerce_inventory_up Whether the inventory health endpoint reports UP.",
                "# TYPE ecommerce_inventory_up gauge",
                f"ecommerce_inventory_up {inventory_up}",
            ]
        return ("\n".join(lines) + "\n").encode()


def inventory_available():
    try:
        with urlopen("http://inventory:8081/actuator/health", timeout=2) as response:
            return int(json.loads(response.read(8192)).get("status") == "UP")
    except (OSError, URLError, ValueError, AttributeError):
        return 0


metrics = Metrics()


class SampleHandler(BaseRequestHandler):
    def handle(self):
        metrics.observe(self.request[0])


class MetricsHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/metrics":
            self.send_error(404)
            return
        body = metrics.exposition(inventory_available())
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    with UDPServer(("", 1514), SampleHandler) as samples:
        Thread(target=samples.serve_forever, daemon=True).start()
        with ThreadingHTTPServer(("", 9108), MetricsHandler) as http:
            http.serve_forever()
