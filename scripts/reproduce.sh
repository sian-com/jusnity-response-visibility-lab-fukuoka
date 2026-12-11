#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの層の不備がそろって再現することを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22100}"
BASE_URL="http://127.0.0.1:${PORT}"
export LAB_BASE_URL="$BASE_URL"

for cmd in curl python3 docker; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: $cmd" >&2
    exit 1
  fi
done

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-form-portal-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-portal-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

python3 - <<'PY'
import json
import os
import secrets
import subprocess
import sys
import urllib.error
import urllib.request

BASE = os.environ["LAB_BASE_URL"]
FORM = "open-day-2026"
OP_A = "tok_demo_operator_a"


def fail(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(1)


def call(method, path, body=None, headers=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_portal",
         "-v", "ON_ERROR_STOP=1", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail("psql failed (rc=%d): %s" % (p.returncode, p.stderr.strip()[-300:]))
    return p.stdout.strip()


def count_events():
    out = psql("SELECT (SELECT count(*) FROM lab_view_events) || ',' || (SELECT count(*) FROM lab_setting_changes);")
    parts = out.split(",")
    if len(parts) != 2 or not all(x.isdigit() for x in parts):
        fail("unexpected event count output: %r" % out)
    return int(parts[0]), int(parts[1])


pre_views, pre_changes = count_events()

nonce = secrets.token_hex(4)
apps = {}
for who in ("A", "B"):
    body = {
        "applicant_name": "試験 申込者%s-%s" % (who, nonce),
        "name_kana": "しけん もうしこみしゃ",
        "school_name": "東京都サンプル区立検証中学校",
        "email": "check-%s-%s@example.invalid" % (who.lower(), nonce),
        "phone": "090-0000-0099",
        "question": "相談内容-%s-%s" % (who, nonce),
    }
    st, txt = call("POST", "/api/forms/%s/responses" % FORM, body)
    if st != 201:
        fail("submit %s expected 201, got %s %s" % (who, st, txt[:200]))
    d = json.loads(txt)
    if not d.get("receipt"):
        fail("submit %s returned no receipt" % who)
    apps[who] = {"receipt": d["receipt"], "body": body}

print("=== [1] Confirmation button shows other applicants' answers ===")
st, txt = call("GET", "/api/forms/%s/confirmation" % FORM, headers={"X-Receipt": apps["A"]["receipt"]})
if st != 200:
    fail("confirmation for A expected 200, got %s" % st)
d = json.loads(txt)
rows = d.get("responses") or []
names = [r.get("applicant_name") for r in rows]
if apps["A"]["body"]["applicant_name"] not in names:
    fail("confirmation for A does not contain A's own answer")
if apps["B"]["body"]["applicant_name"] not in names or apps["B"]["body"]["question"] not in txt:
    fail("expected B's name and question to be visible to A on vulnerable main")
if "佐藤 花子" not in txt or "090-0000-0012" not in txt:
    fail("expected seeded applicant data to be visible to A on vulnerable main")
if apps["B"]["receipt"] not in txt:
    fail("expected B's receipt code to be visible to A on vulnerable main")
print("REPRODUCED [1]: A's confirmation returned %d answers incl. B's name/question, seeded data and B's receipt code." % len(rows))

print("=== [2] Display setting is 'all' and the server does not narrow the response by itself ===")
st, txt = call("GET", "/api/admin/forms/%s" % FORM, headers={"Authorization": "Bearer " + OP_A})
if st != 200:
    fail("admin form GET expected 200, got %s" % st)
scope = json.loads(txt).get("confirmation_scope")
if scope != "all":
    fail("expected confirmation_scope='all' on vulnerable main, got %r" % scope)
print("REPRODUCED [2]: confirmation_scope=%r and the confirmation API returned every answer of the form." % scope)

print("=== [3] Unsafe display setting is accepted without any check ===")
st, txt = call("PUT", "/api/admin/forms/%s/settings" % FORM, {"confirmation_scope": " ALL "},
               headers={"Authorization": "Bearer " + OP_A})
if st != 200 or json.loads(txt).get("confirmation_scope") != "all":
    fail("expected unsafe setting ' ALL ' to be accepted (200, all), got %s %s" % (st, txt[:200]))
print("REPRODUCED [3]: PUT confirmation_scope=' ALL ' was accepted (200) on a form that collects personal data.")

print("=== [4] No view or setting-change records ===")
post_views, post_changes = count_events()
if post_views != pre_views or post_changes != pre_changes:
    fail("expected no new records on vulnerable main (views %d->%d, changes %d->%d)" % (pre_views, post_views, pre_changes, post_changes))
print("REPRODUCED [4]: lab_view_events and lab_setting_changes got 0 new rows (who saw whose answers cannot be counted).")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
