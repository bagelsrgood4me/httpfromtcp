#!/usr/bin/env python3
# Linux-only (relies on TCP_INFO). Requires: Flask, cryptography
import os, ssl, socket, struct, tempfile
import datetime
import ipaddress  # <-- needed for SAN IP addresses
from wsgiref.simple_server import make_server, WSGIServer, WSGIRequestHandler
from flask import Flask, jsonify, request
from cryptography import x509
from cryptography.x509.oid import NameOID
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa

# ---- tcp_info parsing (Linux) ------------------------------------------------
_SOL_TCP = socket.IPPROTO_TCP
_TCP_INFO = getattr(socket, "TCP_INFO", 11)
_TCP_MAXSEG = getattr(socket, "TCP_MAXSEG", 2)

_TCP_INFO_FMT = "<8B24I"
_TCP_INFO_LEN = struct.calcsize(_TCP_INFO_FMT)

IDX = {
    "rto": 0, "ato": 1, "snd_mss": 2, "rcv_mss": 3, "unacked": 4, "sacked": 5,
    "lost": 6, "retrans": 7, "fackets": 8, "last_data_sent": 9, "last_ack_sent": 10,
    "last_data_recv": 11, "last_ack_recv": 12, "pmtu": 13, "rcv_ssthresh": 14,
    "rtt": 15, "rttvar": 16, "snd_ssthresh": 17, "snd_cwnd": 18, "advmss": 19,
    "reordering": 20, "rcv_rtt": 21, "rcv_space": 22, "total_retrans": 23,
}

def _get_tcp_info(sock: socket.socket):
    try:
        blob = sock.getsockopt(_SOL_TCP, _TCP_INFO, _TCP_INFO_LEN)
        if len(blob) < _TCP_INFO_LEN:
            return {}
        u32s = struct.unpack("<24I", blob[8:8+24*4])
        info = {
            "snd_mss":       int(u32s[IDX["snd_mss"]]),
            "rcv_mss":       int(u32s[IDX["rcv_mss"]]),
            "advmss":        int(u32s[IDX["advmss"]]),
            "pmtu":          int(u32s[IDX["pmtu"]]),
            "rtt_usecs":     int(u32s[IDX["rtt"]]),
            "rttvar_usecs":  int(u32s[IDX["rttvar"]]),
            "snd_cwnd":      int(u32s[IDX["snd_cwnd"]]),
            "snd_ssthresh":  int(u32s[IDX["snd_ssthresh"]]),
            "total_retrans": int(u32s[IDX["total_retrans"]]),
            "unacked":       int(u32s[IDX["unacked"]]),
            "sacked":        int(u32s[IDX["sacked"]]),
            "lost":          int(u32s[IDX["lost"]]),
            "retrans":       int(u32s[IDX["retrans"]]),
            "fackets":       int(u32s[IDX["fackets"]]),
            "reordering":    int(u32s[IDX["reordering"]]),
            "rcv_space":     int(u32s[IDX["rcv_space"]]),
        }
    except OSError:
        info = {}

    try:
        info["tcp_maxseg"] = int(sock.getsockopt(_SOL_TCP, _TCP_MAXSEG))
    except OSError:
        pass

    return info

# ---- Self-signed cert generation --------------------------------------------

def _make_self_signed_cert():
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = issuer = x509.Name([
        x509.NameAttribute(NameOID.ORGANIZATION_NAME, u"dev-cert"),
        x509.NameAttribute(NameOID.COMMON_NAME, u"localhost"),
    ])
    now = datetime.datetime.now(datetime.UTC)  # timezone-aware UTC
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(hours=1))
        .not_valid_after(now + datetime.timedelta(days=365))
        .add_extension(
            x509.SubjectAlternativeName([
                x509.DNSName(u"localhost"),
                x509.IPAddress(ipaddress.ip_address("127.0.0.1")),
                x509.IPAddress(ipaddress.ip_address("::1")),
            ]),
            critical=False
        )
        .sign(key, hashes.SHA256())
    )
    cert_pem = cert.public_bytes(serialization.Encoding.PEM)
    key_pem = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.TraditionalOpenSSL,
        serialization.NoEncryption(),
    )
    cert_file = tempfile.NamedTemporaryFile(delete=False, suffix=".pem")
    key_file  = tempfile.NamedTemporaryFile(delete=False, suffix=".pem")
    cert_file.write(cert_pem); cert_file.flush()
    key_file.write(key_pem);  key_file.flush()
    return cert_file.name, key_file.name

# ---- Custom TLS WSGI server so we see the real socket -----------------------

class TLSWSGIServer(WSGIServer):
    def __init__(self, server_address, app, context: ssl.SSLContext, handler_cls):
        super().__init__(server_address, handler_cls)
        self.set_app(app)
        self._sslctx = context

    def get_request(self):
        newsock, addr = self.socket.accept()
        ssock = self._sslctx.wrap_socket(newsock, server_side=True)
        return ssock, addr

class MetricsRequestHandler(WSGIRequestHandler):
    def get_environ(self):
        env = super().get_environ()
        try:
            s = self.connection  # SSLSocket
            ti = _get_tcp_info(s)
            env["tcp_metrics"] = ti
            env["remote_addr"] = "%s:%s" % self.client_address
            env["local_addr"]  = "%s:%s" % (s.getsockname()[0], s.getsockname()[1])
        except Exception:
            pass
        return env

# ---- Flask app ---------------------------------------------------------------

app = Flask(__name__)

@app.route("/")
def index():
    return "hello over TLS 1.2 👋\n"

@app.route("/mss", methods=["GET", "POST"])
def mss():
    env = request.environ
    ti = env.get("tcp_metrics", {}) or {}
    out = {
        "remote_addr": env.get("remote_addr"),
        "local_addr":  env.get("local_addr"),
        **ti
    }
    return jsonify(out)

def _parse_addr(default=":8443"):
    addr = os.getenv("ADDR", default)
    if addr.startswith(":"):
        host, port = "0.0.0.0", int(addr[1:])
    elif ":" in addr:
        host, port = addr.split(":", 1)
        port = int(port)
    else:
        host, port = "0.0.0.0", int(addr)
    return host, port

def serve():
    host, port = _parse_addr()
    cert_path, key_path = _make_self_signed_cert()

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.maximum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_ciphers("ECDHE+AESGCM:ECDHE+CHACHA20")
    ctx.load_cert_chain(certfile=cert_path, keyfile=key_path)

    httpd = TLSWSGIServer((host, port), app, ctx, MetricsRequestHandler)
    sa = httpd.socket.getsockname()
    print(f"listening on https://{sa[0]}:{sa[1]} (TLS1.2 only)")
    httpd.serve_forever()

if __name__ == "__main__":
    serve()
