#!/usr/bin/env bash
# solution（多層修正済み）の4つの層を確かめる。正常系（本人の確認・運用者の一覧・安全な設定変更）も確かめる。
# どの層の修正を1つ戻しても終了コード 1 で止まる（最初に期待と違った検査で止まる）。
#
# 自分の修正（main から直した構成）を確かめるとき：
#   LAB_ALLOW_ANY_VARIANT=1  ready の variant を問わず、サービス識別子だけを確かめる
#   LAB_REPO_DIR=<リポジトリ>  docker compose exec で DB を読むリポジトリの場所（スクリプトをリポジトリの外に置いたとき）
set -euo pipefail

cd "${LAB_REPO_DIR:-$(dirname "$0")/..}"
if [[ ! -f docker-compose.yml ]]; then
  echo "ERROR: docker-compose.yml not found in $(pwd) (set LAB_REPO_DIR to the lab repository)" >&2
  exit 1
fi
PORT="${LAB_PORT:-22100}"
BASE_URL="http://127.0.0.1:${PORT}"
export LAB_BASE_URL="$BASE_URL"

for cmd in curl python3 docker; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: $cmd" >&2
    exit 1
  fi
done

want_variant="hardened-solution"
if [[ "${LAB_ALLOW_ANY_VARIANT:-0}" == "1" ]]; then
  want_variant=""
fi

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready, variant=${want_variant:-any}) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); w=sys.argv[1]; sys.exit(0 if d.get("service")=="jusnity-form-portal-lab" and (not w or d.get("variant")==w) else 1)' "$want_variant" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-portal-lab (variant=${want_variant:-any}) did not become ready on ${BASE_URL}" >&2
  if [[ -n "$want_variant" ]]; then
    echo "HINT: to check your own fix made from main, run with LAB_ALLOW_ANY_VARIANT=1" >&2
  fi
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
SEED_MARKERS = ("山田 太郎", "佐藤 花子", "鈴木 一郎", "高橋 美咲", "田中 健太",
                "090-0000-0011", "090-0000-0012", "090-0000-0013", "090-0000-0014", "090-0000-0015",
                "example.invalid")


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
            return r.status, r.read().decode("utf-8", "replace"), {k.lower(): v for k, v in r.headers.items()}
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), {k.lower(): v for k, v in e.headers.items()}


def jload(txt, what):
    try:
        return json.loads(txt)
    except ValueError:
        fail("%s: response is not JSON: %r" % (what, txt[:200]))


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_portal",
         "-v", "ON_ERROR_STOP=1", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail("psql failed (rc=%d): %s" % (p.returncode, p.stderr.strip()[-300:]))
    return p.stdout.strip()


def db_scope():
    out = psql("SELECT confirmation_scope FROM lab_forms WHERE form_code = '%s';" % FORM)
    if out not in ("own", "all"):
        fail("unexpected confirmation_scope in DB: %r" % out)
    return out


def confirm(receipt_header):
    return call("GET", "/api/forms/%s/confirmation" % FORM, headers=receipt_header)


def check_own_only(who, apps, label):
    me, other = apps[who], apps["B" if who == "A" else "A"]
    st, txt, hdr = confirm({"X-Receipt": me["receipt"]})
    if st != 200:
        fail("%s: confirmation for %s expected 200, got %s" % (label, who, st))
    if "no-store" not in hdr.get("cache-control", ""):
        fail("%s: confirmation for %s lacks Cache-Control: no-store" % (label, who))
    d = jload(txt, label)
    rows = d.get("responses")
    if not isinstance(rows, list) or len(rows) != 1:
        fail("%s: confirmation for %s must return exactly 1 answer, got %r" % (label, who, rows if not isinstance(rows, list) else len(rows)))
    r = rows[0]
    if r.get("applicant_name") != me["body"]["applicant_name"] or r.get("question") != me["body"]["question"]:
        fail("%s: confirmation for %s does not show the applicant's own answer" % (label, who))
    # 応答が \uXXXX でエスケープされていても見逃さないよう、パースし直した文字列でも探す
    seen = txt + "\n" + json.dumps(d, ensure_ascii=False)
    for marker in (other["body"]["applicant_name"], other["body"]["question"], other["receipt"], other["body"]["email"]) + SEED_MARKERS[:10]:
        if marker in seen:
            fail("%s: confirmation for %s leaked another applicant's value %r" % (label, who, marker))
    if "receipt_code" in seen or me["receipt"] in seen:
        fail("%s: confirmation for %s returned the internal receipt column/value" % (label, who))


start_view = int(psql("SELECT coalesce(max(event_id), 0) FROM lab_view_events;"))
start_change = int(psql("SELECT coalesce(max(change_id), 0) FROM lab_setting_changes;"))
expected_views = []
expected_changes = []
# 運用者キーが無効な運用者 API の要求（401）の数。これらの記録は任意（記録しても、しなくても合格）なので、
# 1対1の照合からは外し、層4で「運用者 ID が空・許可/受付の判定でない・送った数以下」だけを確かめる
unauth_op_views = 0
unauth_op_changes = 0
# 認証できた運用者の、回答一覧以外の閲覧系の要求（フォーム設定の取得）の数。これらの記録も任意なので、
# 1対1の照合からは外し、層4で「回答を表示していない・運用者 ID がある・送った数以下」だけを確かめる
auth_other_op_views = 0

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
    st, txt, _ = call("POST", "/api/forms/%s/responses" % FORM, body)
    if st != 201:
        fail("submit %s expected 201, got %s %s" % (who, st, txt[:200]))
    d = jload(txt, "submit")
    if not d.get("receipt") or not isinstance(d.get("response_id"), int):
        fail("submit %s returned no receipt/response_id" % who)
    apps[who] = {"receipt": d["receipt"], "id": d["response_id"], "body": body}
if apps["A"]["receipt"] == apps["B"]["receipt"]:
    fail("receipts must differ")

# ------------------------------------------------------------------ 層1
print("=== [1] Layer 1 (setting): the form is published with confirmation_scope='own' ===")
st, txt, _ = call("GET", "/api/admin/forms/%s" % FORM, headers={"Authorization": "Bearer " + OP_A})
if st != 200:
    fail("admin form GET expected 200, got %s" % st)
auth_other_op_views += 1
scope = jload(txt, "admin form").get("confirmation_scope")
if scope != "own" or db_scope() != "own":
    fail("expected confirmation_scope='own' (api=%r)" % scope)
st, _, _ = call("GET", "/api/admin/forms/%s" % FORM, headers={"Authorization": "Bearer " + apps["A"]["receipt"]})
if st != 401:
    fail("admin form GET with a respondent receipt expected 401, got %s" % st)
unauth_op_views += 1
for who in ("A", "B"):
    check_own_only(who, apps, "L1")
    expected_views.append(("confirmation", "respondent", apps[who]["id"], None, [apps[who]["id"]], "allowed"))
print("PASS [1]: confirmation_scope='own' (API and DB); A and B each see only their own answer.")

# ------------------------------------------------------------------ 層2
print("=== [2] Layer 2 (code): even if the setting is mis-set to 'all', the server returns only the own answer ===")
out = psql("UPDATE lab_forms SET confirmation_scope = 'all' WHERE form_code = '%s';" % FORM)
if "UPDATE 1" not in out or db_scope() != "all":
    fail("could not mis-set confirmation_scope to 'all' for the test (psql=%r)" % out)
try:
    for who in ("A", "B"):
        check_own_only(who, apps, "L2")
        expected_views.append(("confirmation", "respondent", apps[who]["id"], None, [apps[who]["id"]], "allowed"))
finally:
    psql("UPDATE lab_forms SET confirmation_scope = 'own' WHERE form_code = '%s';" % FORM)
if db_scope() != "own":
    fail("could not restore confirmation_scope='own'")

bad = "bad-" + secrets.token_hex(8)
for label, hdr in (("no receipt", {}),
                   ("unknown receipt", {"X-Receipt": bad}),
                   ("receipt in Authorization", {"Authorization": "Bearer " + apps["A"]["receipt"]})):
    st, txt, _ = confirm(hdr)
    if st != 401:
        fail("L2: confirmation with %s expected 401, got %s" % (label, st))
    for marker in (apps["A"]["body"]["applicant_name"], apps["B"]["body"]["applicant_name"]) + SEED_MARKERS[:5]:
        if marker in txt:
            fail("L2: 401 body for %s leaked %r" % (label, marker))
    expected_views.append(("confirmation", "respondent", None, None, [], "denied_unauthenticated"))

st, txt, _ = call("GET", "/api/admin/forms/%s/responses" % FORM, headers={"Authorization": "Bearer " + OP_A})
if st != 200:
    fail("operator responses list expected 200, got %s" % st)
lst = jload(txt, "operator list")
ids = [r.get("response_id") for r in lst.get("responses", [])]
if len(ids) < 7 or apps["A"]["id"] not in ids or apps["B"]["id"] not in ids or "佐藤 花子" not in txt:
    fail("operator responses list should contain all answers (got ids=%r)" % ids)
expected_views.append(("admin_responses", "operator", None, 1, ids, "allowed"))
st, _, _ = call("GET", "/api/admin/forms/%s/responses" % FORM, headers={"X-Receipt": apps["A"]["receipt"]})
if st != 401:
    fail("operator responses list without operator key expected 401, got %s" % st)
unauth_op_views += 1
print("PASS [2]: with the DB setting forced to 'all', A and B still saw only their own answer; 3 bad receipts -> 401; operator list OK.")

# ------------------------------------------------------------------ 層3
print("=== [3] Layer 3 (operation check): unsafe 'all' is rejected for a form that collects personal data ===")
try:
    for v in ("all", "ALL", " all ", "All\t"):
        st, txt, _ = call("PUT", "/api/admin/forms/%s/settings" % FORM, {"confirmation_scope": v},
                          headers={"Authorization": "Bearer " + OP_A})
        if st != 422 or jload(txt, "unsafe put").get("detail") != "unsafe_setting_rejected":
            fail("PUT confirmation_scope=%r expected 422 unsafe_setting_rejected, got %s %s" % (v, st, txt[:200]))
        if db_scope() != "own":
            fail("PUT confirmation_scope=%r changed the setting" % v)
        expected_changes.append((1, "confirmation_scope", "own", "all", "rejected_unsafe"))
    st, txt, _ = call("PUT", "/api/admin/forms/%s/settings" % FORM, {"confirmation_scope": "everyone"},
                      headers={"Authorization": "Bearer " + OP_A})
    if st != 422 or db_scope() != "own":
        fail("PUT confirmation_scope='everyone' expected 422 and no change, got %s" % st)
    expected_changes.append((1, "confirmation_scope", "own", "everyone", "rejected_invalid"))
finally:
    # 途中で失敗しても、次の実行が層1で誤って止まらないよう設定を 'own' に戻す
    psql("UPDATE lab_forms SET confirmation_scope = 'own' WHERE form_code = '%s';" % FORM)
st, _, _ = call("PUT", "/api/admin/forms/%s/settings" % FORM, {"confirmation_scope": "own"},
                headers={"Authorization": "Bearer " + apps["A"]["receipt"]})
if st != 401:
    fail("PUT with a respondent receipt expected 401, got %s" % st)
unauth_op_changes += 1

old_msg = psql("SELECT closing_message FROM lab_forms WHERE form_code = '%s';" % FORM)
new_msg = "受付ありがとうございました（検証 %s）" % nonce
st, txt, _ = call("PUT", "/api/admin/forms/%s/settings" % FORM, {"closing_message": new_msg},
                  headers={"Authorization": "Bearer " + OP_A})
if st != 200 or jload(txt, "safe put").get("closing_message") != new_msg:
    fail("safe closing_message change expected 200, got %s %s" % (st, txt[:200]))
expected_changes.append((1, "closing_message", old_msg, new_msg, "applied"))
st, txt, _ = call("PUT", "/api/admin/forms/%s/settings" % FORM, {"confirmation_scope": "own"},
                  headers={"Authorization": "Bearer " + OP_A})
if st != 200 or jload(txt, "own put").get("confirmation_scope") != "own":
    fail("safe confirmation_scope='own' change expected 200, got %s" % st)
expected_changes.append((1, "confirmation_scope", "own", "own", "applied"))
st, html_body, _ = call("GET", "/forms/%s/done" % FORM)
if st != 200 or nonce not in html_body:
    fail("done page should render the updated closing message (status %s)" % st)
print("PASS [3]: 4 spellings of 'all' -> 422 with no change; invalid -> 422; receipt as operator -> 401; safe changes -> 200.")

# ------------------------------------------------------------------ 層4
print("=== [4] Layer 4 (records): every confirmation view, authenticated operator responses list and authenticated setting change of this run is recorded 1-to-1 without personal data ===")
raw_views = psql(
    "SELECT coalesce(json_agg(t ORDER BY t.event_id)::text, '[]') FROM ("
    "SELECT event_id, form_code, endpoint_kind, viewer_kind, viewer_response_id, viewer_operator_id, "
    "shown_response_ids, shown_count, decision FROM lab_view_events WHERE event_id > %d) t;" % start_view)
raw_changes = psql(
    "SELECT coalesce(json_agg(t ORDER BY t.change_id)::text, '[]') FROM ("
    "SELECT change_id, form_code, operator_id, field, old_value, new_value, decision FROM lab_setting_changes "
    "WHERE change_id > %d) t;" % start_change)
views = json.loads(raw_views)
changes = json.loads(raw_changes)


def is_matched_view(r):
    # 1対1で照合する記録：確認 API の要求と、認証できた運用者の回答一覧（admin_responses）
    if r["endpoint_kind"] == "confirmation":
        return True
    return r["endpoint_kind"] == "admin_responses" and r["viewer_operator_id"] is not None


def granted(decision):
    return str(decision or "").strip().lower() in ("allowed", "applied")


# 照合しない運用者 API の閲覧の記録（任意）：運用者キーが無効な要求と、認証できた運用者のフォーム設定の取得
optional_views = [r for r in views if not is_matched_view(r)]
optional_unauth_views = [r for r in optional_views if r["viewer_operator_id"] is None]
optional_auth_views = [r for r in optional_views if r["viewer_operator_id"] is not None]
optional_changes = [r for r in changes if r["operator_id"] is None]
for r in optional_views:
    if r["shown_response_ids"]:
        fail("an optional operator view record (other than the responses list) must not show answers: %r" % r)
for r in optional_unauth_views:
    if granted(r["decision"]):
        fail("a view record for an operator request without a valid operator key must not be allowed: %r" % r)
for r in optional_auth_views:
    if r["viewer_operator_id"] != 1:
        fail("an optional view record of an authenticated operator request has the wrong operator id: %r" % r)
for r in optional_changes:
    if granted(r["decision"]):
        fail("a setting-change record without an authenticated operator must not be applied: %r" % r)
if (len(optional_unauth_views) > unauth_op_views or len(optional_auth_views) > auth_other_op_views
        or len(optional_changes) > unauth_op_changes):
    fail("more optional operator records than requests sent (unauthenticated views %d > %d, "
         "authenticated form-setting views %d > %d, or unauthenticated changes %d > %d)"
         % (len(optional_unauth_views), unauth_op_views, len(optional_auth_views), auth_other_op_views,
            len(optional_changes), unauth_op_changes))

actual_views = [(r["endpoint_kind"], r["viewer_kind"], r["viewer_response_id"], r["viewer_operator_id"],
                 r["shown_response_ids"], r["decision"]) for r in views if is_matched_view(r)]
if actual_views != expected_views:
    fail("view records mismatch\nexpected (%d): %r\nactual   (%d): %r" % (len(expected_views), expected_views, len(actual_views), actual_views))
for r in views:
    if r["form_code"] != FORM or r["shown_count"] != len(r["shown_response_ids"]):
        fail("view record has wrong form_code/shown_count: %r" % r)
actual_changes = [(r["operator_id"], r["field"], r["old_value"], r["new_value"], r["decision"])
                  for r in changes if r["operator_id"] is not None]
if actual_changes != expected_changes:
    fail("setting change records mismatch\nexpected (%d): %r\nactual   (%d): %r" % (len(expected_changes), expected_changes, len(actual_changes), actual_changes))

# 個人情報の有無は、学習者が足した列も含めて全列で確かめる（上の照合は決まった列だけを見ている）
full_views = psql(
    "SELECT coalesce(json_agg(to_jsonb(t) ORDER BY t.event_id)::text, '[]') FROM lab_view_events t "
    "WHERE t.event_id > %d;" % start_view)
full_changes = psql(
    "SELECT coalesce(json_agg(to_jsonb(t) ORDER BY t.change_id)::text, '[]') FROM lab_setting_changes t "
    "WHERE t.change_id > %d;" % start_change)
record_blob = "\n".join((raw_views, raw_changes, full_views, full_changes,
                         json.dumps(json.loads(full_views), ensure_ascii=False),
                         json.dumps(json.loads(full_changes), ensure_ascii=False)))
secrets_in_scope = [apps["A"]["receipt"], apps["B"]["receipt"], bad, OP_A, "tok_demo_operator_b",
                    apps["A"]["body"]["applicant_name"], apps["B"]["body"]["applicant_name"],
                    apps["A"]["body"]["question"], apps["B"]["body"]["question"],
                    apps["A"]["body"]["email"], apps["B"]["body"]["email"]] + list(SEED_MARKERS)
for m in secrets_in_scope:
    if m in record_blob:
        fail("personal data or secret %r found in records" % m)
print("PASS [4]: %d view records and %d setting-change records matched 1-to-1 (%d optional records of other operator requests), with no names, questions, receipts or keys."
      % (len(actual_views), len(actual_changes), len(optional_views) + len(optional_changes)))
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
