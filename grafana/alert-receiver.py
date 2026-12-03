import json
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer


class AlertReceiver(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_empty(204 if self.path == "/health" else 404)

    def do_POST(self):
        if self.path != "/alerts":
            self.send_empty(404)
            return

        try:
            length = int(self.headers.get("Content-Length", ""))
            if not 0 < length <= 262144:
                raise ValueError("invalid content length")
            payload = json.loads(self.rfile.read(length))
            alerts = payload["alerts"]
            if not isinstance(alerts, list) or not alerts:
                raise ValueError("missing alerts")
            if any(
                alert["status"] not in ("firing", "resolved")
                or not isinstance(alert["labels"], dict)
                for alert in alerts
            ):
                raise ValueError("invalid alert")
        except (ValueError, KeyError, TypeError):
            self.send_empty(400)
            return

        received = time.time()
        for alert in alerts:
            print(json.dumps({
                "received_unix": received,
                "received_at": datetime.fromtimestamp(received, timezone.utc).isoformat(),
                "status": alert["status"],
                "labels": alert["labels"],
                "starts_at": alert.get("startsAt"),
                "ends_at": alert.get("endsAt"),
            }), flush=True)
        self.send_empty(204)

    def send_empty(self, status):
        self.send_response(status)
        self.end_headers()

    def log_message(self, format, *args):
        pass


class AlertServer(HTTPServer):
    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(5)
        return connection, address


if __name__ == "__main__":
    AlertServer(("127.0.0.1", 9301), AlertReceiver).serve_forever()
