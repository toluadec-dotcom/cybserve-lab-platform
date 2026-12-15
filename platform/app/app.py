"""Lab 01 app tier: a small Flask API backed by MySQL on RDS.

Credentials come from the RDS-managed secret in Secrets Manager. The secret is
re-read when a connection is refused, because RDS rotates the password.
"""
import json
import os
import time
import urllib.request

import boto3
import pymysql
from flask import Flask, jsonify, request

REGION = os.environ["AWS_REGION"]
SECRET_ARN = os.environ["DB_SECRET_ARN"]
DB_HOST = os.environ["DB_HOST"]
DB_NAME = os.environ["DB_NAME"]
VERSION = os.environ.get("APP_VERSION", "dev")
# TLS to the database, checked against the RDS certificate authorities and the
# host name. The database also refuses plain connections (require_secure_transport).
CA_BUNDLE = os.environ.get("DB_CA_BUNDLE")
TLS = {"ssl_ca": CA_BUNDLE, "ssl_verify_cert": True, "ssl_verify_identity": True} if CA_BUNDLE else {}

app = Flask(__name__)
_secrets = boto3.client("secretsmanager", region_name=REGION)
_creds = {"value": None, "at": 0.0}


def creds(force=False):
    if force or _creds["value"] is None or time.time() - _creds["at"] > 300:
        raw = _secrets.get_secret_value(SecretId=SECRET_ARN)["SecretString"]
        _creds["value"] = json.loads(raw)
        _creds["at"] = time.time()
    return _creds["value"]


def connect():
    for attempt in (1, 2):
        c = creds(force=attempt == 2)
        try:
            return pymysql.connect(host=DB_HOST, user=c["username"], password=c["password"],
                                   database=DB_NAME, connect_timeout=3, autocommit=True, **TLS)
        except pymysql.err.OperationalError as e:
            # 1045 = access denied: the password may have been rotated, so re-read it once.
            if attempt == 1 and e.args and e.args[0] == 1045:
                continue
            raise


def ensure_table():
    with connect() as conn, conn.cursor() as cur:
        cur.execute("""CREATE TABLE IF NOT EXISTS items (
            id INT AUTO_INCREMENT PRIMARY KEY,
            name VARCHAR(200) NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP)""")


def imds(path):
    try:
        tok_req = urllib.request.Request("http://169.254.169.254/latest/api/token", method="PUT",
                                         headers={"X-aws-ec2-metadata-token-ttl-seconds": "60"})
        token = urllib.request.urlopen(tok_req, timeout=1).read().decode()
        req = urllib.request.Request("http://169.254.169.254/latest/meta-data/" + path,
                                     headers={"X-aws-ec2-metadata-token": token})
        return urllib.request.urlopen(req, timeout=1).read().decode()
    except Exception:
        return "unknown"


INSTANCE = {"id": imds("instance-id"), "az": imds("placement/availability-zone")}


@app.get("/api/live")
def live():
    # Liveness: is this process able to answer at all? Never checks the database.
    return jsonify(status="alive", version=VERSION)


@app.get("/api/ready")
def ready():
    # Readiness: can this instance do useful work? 503 takes it out of the target group.
    try:
        with connect() as conn, conn.cursor() as cur:
            cur.execute("SELECT 1")
        return jsonify(status="ready")
    except Exception as e:
        # Log the reason on the server; don't show internals to the public.
        print(f"ready: {type(e).__name__}: {e}", flush=True)
        return jsonify(status="not ready"), 503


@app.get("/api/items")
def list_items():
    with connect() as conn, conn.cursor() as cur:
        cur.execute("SELECT id, name, created_at FROM items ORDER BY id DESC LIMIT 20")
        rows = [{"id": r[0], "name": r[1], "created_at": r[2].isoformat()} for r in cur.fetchall()]
    return jsonify(items=rows)


@app.post("/api/items")
def add_item():
    # Writes are open to anyone on purpose (it's a demo); the WAF rate rule limits them.
    body = request.get_json(silent=True)
    name = body.get("name") if isinstance(body, dict) else None
    if not isinstance(name, str) or not name.strip():
        return jsonify(error="name must be a non-empty string"), 400
    name = name.strip()[:200]
    with connect() as conn, conn.cursor() as cur:
        cur.execute("INSERT INTO items (name) VALUES (%s)", (name,))
    return jsonify(added=name), 201


@app.get("/api/stats")
def stats():
    with connect() as conn, conn.cursor() as cur:
        cur.execute("SELECT COUNT(*), MAX(id) FROM items")
        count, last_id = cur.fetchone()
    return jsonify(count=count, last_id=last_id)


@app.get("/api/whoami")
def whoami():
    return jsonify(instance=INSTANCE["id"], az=INSTANCE["az"], version=VERSION)


try:
    ensure_table()
except Exception as e:  # keep serving /api/live; /api/ready will report the problem
    print(f"startup: could not create table yet: {type(e).__name__}: {e}", flush=True)
