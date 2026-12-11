"""架空の申込フォーム（教材用）。

回答者は申込を送ると受付番号（receipt）を受け取り、完了画面の「入力内容を確認する」ボタンで
自分の入力内容を確かめられる。運用者はフォームの設定を変え、回答の一覧を見られる。
"""
import os
import secrets
from typing import Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-form-portal-lab"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="lab form portal", docs_url=None, redoc_url=None, openapi_url=None)


def db():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def get_form(conn, form_code: str):
    form = conn.execute(
        "SELECT form_id, form_code, title, collects_personal, is_open, confirmation_scope, closing_message "
        "FROM lab_forms WHERE form_code = %s",
        (form_code,),
    ).fetchone()
    if not form:
        raise HTTPException(status_code=404, detail="form_not_found")
    return form


def require_operator(conn, authorization: Optional[str]):
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="operator_login_required")
    op = conn.execute(
        "SELECT operator_id, display_name FROM lab_operators WHERE login_key = %s",
        (authorization[len("Bearer "):],),
    ).fetchone()
    if not op:
        raise HTTPException(status_code=401, detail="operator_login_required")
    return op


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) AS n FROM lab_forms").fetchone()["n"]
    return {"service": SERVICE, "variant": VARIANT, "forms_seeded": n}


# ---------------------------------------------------------------- 回答者の画面

FORM_PAGE = """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>{title}</title></head>
<body>
<h1>{title}</h1>
<form id="f">
  <p><label>氏名 <input name="applicant_name" required></label></p>
  <p><label>ふりがな <input name="name_kana" required></label></p>
  <p><label>在籍中学校 <input name="school_name" required></label></p>
  <p><label>メール <input name="email" type="email" required></label></p>
  <p><label>電話 <input name="phone" required></label></p>
  <p><label>質問や相談したいこと <textarea name="question"></textarea></label></p>
  <p><button type="submit">申し込む</button></p>
</form>
<script>
document.getElementById("f").addEventListener("submit", async (ev) => {{
  ev.preventDefault();
  const body = Object.fromEntries(new FormData(ev.target).entries());
  const r = await fetch("/api/forms/{code}/responses", {{
    method: "POST", headers: {{"Content-Type": "application/json"}}, body: JSON.stringify(body)
  }});
  const d = await r.json();
  if (r.status === 201) {{
    sessionStorage.setItem("lab_receipt", d.receipt);
    location.href = "/forms/{code}/done";
  }} else {{
    alert("送信できませんでした");
  }}
}});
</script>
</body></html>
"""

DONE_PAGE = """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>{title}</title></head>
<body>
<h1>{title}</h1>
<p id="msg"></p>
<p><button id="confirm">入力内容を確認する</button></p>
<table border="1"><thead><tr><th>氏名</th><th>ふりがな</th><th>在籍中学校</th><th>質問や相談したいこと</th></tr></thead>
<tbody id="rows"></tbody></table>
<script>
document.getElementById("msg").textContent = {closing_message_js};
document.getElementById("confirm").addEventListener("click", async () => {{
  const r = await fetch("/api/forms/{code}/confirmation", {{
    headers: {{"X-Receipt": sessionStorage.getItem("lab_receipt") || ""}}
  }});
  const d = await r.json();
  const tb = document.getElementById("rows");
  tb.textContent = "";
  for (const x of (d.responses || [])) {{
    const tr = document.createElement("tr");
    for (const k of ["applicant_name", "name_kana", "school_name", "question"]) {{
      const td = document.createElement("td");
      td.textContent = x[k] || "";
      tr.appendChild(td);
    }}
    tb.appendChild(tr);
  }}
}});
</script>
</body></html>
"""


def js_string(s: str) -> str:
    import json

    return json.dumps(s, ensure_ascii=True).replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")


def html_escape(s: str) -> str:
    import html

    return html.escape(s, quote=True)


@app.get("/forms/{form_code}", response_class=HTMLResponse)
def form_page(form_code: str):
    with db() as conn:
        form = get_form(conn, form_code)
    return FORM_PAGE.format(title=html_escape(form["title"]), code=html_escape(form["form_code"]))


@app.get("/forms/{form_code}/done", response_class=HTMLResponse)
def done_page(form_code: str):
    with db() as conn:
        form = get_form(conn, form_code)
    return DONE_PAGE.format(
        title=html_escape(form["title"]),
        code=html_escape(form["form_code"]),
        closing_message_js=js_string(form["closing_message"]),
    )


class Application(BaseModel):
    applicant_name: str = Field(min_length=1, max_length=60)
    name_kana: str = Field(min_length=1, max_length=60)
    school_name: str = Field(min_length=1, max_length=80)
    email: str = Field(min_length=3, max_length=120)
    phone: str = Field(min_length=3, max_length=20)
    question: str = Field(default="", max_length=400)


@app.post("/api/forms/{form_code}/responses", status_code=201)
def submit(form_code: str, body: Application):
    with db() as conn:
        form = get_form(conn, form_code)
        if not form["is_open"]:
            raise HTTPException(status_code=404, detail="form_not_found")
        receipt = secrets.token_urlsafe(24)
        row = conn.execute(
            "INSERT INTO lab_responses (form_id, receipt_code, applicant_name, name_kana, school_name, email, phone, question) "
            "VALUES (%s, %s, %s, %s, %s, %s, %s, %s) RETURNING response_id",
            (form["form_id"], receipt, body.applicant_name, body.name_kana, body.school_name,
             body.email, body.phone, body.question),
        ).fetchone()
    return {"receipt": receipt, "response_id": row["response_id"], "confirm_url": f"/forms/{form_code}/done"}


@app.get("/api/forms/{form_code}/confirmation")
def confirmation(form_code: str, x_receipt: Optional[str] = Header(default=None)):
    """完了画面の「入力内容を確認する」ボタンが呼ぶ API。"""
    if not x_receipt:
        raise HTTPException(status_code=401, detail="receipt_required")
    with db() as conn:
        form = get_form(conn, form_code)
        me = conn.execute(
            "SELECT response_id FROM lab_responses WHERE form_id = %s AND receipt_code = %s",
            (form["form_id"], x_receipt),
        ).fetchone()
        if not me:
            raise HTTPException(status_code=401, detail="receipt_required")

        # 表示する範囲はフォームの表示設定（confirmation_scope）に従う
        if form["confirmation_scope"] == "all":
            rows = conn.execute(
                "SELECT * FROM lab_responses WHERE form_id = %s ORDER BY response_id",
                (form["form_id"],),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM lab_responses WHERE response_id = %s",
                (me["response_id"],),
            ).fetchall()
    return {"form_code": form_code, "scope": form["confirmation_scope"], "count": len(rows), "responses": rows}


# ---------------------------------------------------------------- 運用者の API


@app.get("/api/admin/forms/{form_code}")
def admin_form(form_code: str, authorization: Optional[str] = Header(default=None)):
    with db() as conn:
        require_operator(conn, authorization)
        form = get_form(conn, form_code)
    return {
        "form_code": form["form_code"],
        "title": form["title"],
        "collects_personal": form["collects_personal"],
        "is_open": form["is_open"],
        "confirmation_scope": form["confirmation_scope"],
        "closing_message": form["closing_message"],
    }


class SettingsUpdate(BaseModel):
    confirmation_scope: Optional[str] = Field(default=None, max_length=40)
    closing_message: Optional[str] = Field(default=None, max_length=400)


@app.put("/api/admin/forms/{form_code}/settings")
def admin_update_settings(form_code: str, body: SettingsUpdate, authorization: Optional[str] = Header(default=None)):
    with db() as conn:
        require_operator(conn, authorization)
        form = get_form(conn, form_code)
        if body.confirmation_scope is not None:
            value = body.confirmation_scope.strip().lower()
            if value not in ("own", "all"):
                raise HTTPException(status_code=422, detail="invalid_value")
            # 変更はそのまま反映される（確認の手順は無い）
            conn.execute(
                "UPDATE lab_forms SET confirmation_scope = %s, updated_at = now() WHERE form_id = %s",
                (value, form["form_id"]),
            )
        if body.closing_message is not None:
            conn.execute(
                "UPDATE lab_forms SET closing_message = %s, updated_at = now() WHERE form_id = %s",
                (body.closing_message, form["form_id"]),
            )
        form = get_form(conn, form_code)
    return {"form_code": form_code, "confirmation_scope": form["confirmation_scope"], "closing_message": form["closing_message"]}


@app.get("/api/admin/forms/{form_code}/responses")
def admin_responses(form_code: str, authorization: Optional[str] = Header(default=None)):
    """運用者は全回答を見られる（これは正しい権限）。"""
    with db() as conn:
        require_operator(conn, authorization)
        form = get_form(conn, form_code)
        rows = conn.execute(
            "SELECT response_id, applicant_name, name_kana, school_name, email, phone, question, submitted_at "
            "FROM lab_responses WHERE form_id = %s ORDER BY response_id",
            (form["form_id"],),
        ).fetchall()
    return {"form_code": form_code, "count": len(rows), "responses": rows}
