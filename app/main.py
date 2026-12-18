"""
教材用の最小「作業用ファイル置き場＋点検 API」（非公式・架空データ・防御が欠けた main ブランチ）。

- 委託元（owner）の顧客情報を、委託先（vendor）が作業用コピーとしてファイル置き場（/srv/workspace）へ書き出す。
- 作業用コピーは所在台帳（work_copy_ledger）で管理し、委託先は作業後に削除して、委託の終了時に
  「削除完了」を報告する。委託元は点検 API で、契約ごとの残存を確かめる。

この main ブランチには、教材用に次の欠陥を意図的に残している（侵入の手口は扱わない）。
  1. 調査用（purpose = investigation）の書き出しは、台帳に載せずにファイル置き場へ置かれる。
  2. 削除完了の報告は、委託先の申告（deleted = true）だけで受け付ける。点検 API も台帳しか見ず、
     ファイル置き場に実際に残っているファイルを確かめない。
  3. 保持期限（retain_days）を受け取っても台帳に記録せず、期限を過ぎたコピーも取得・保持できる。
  4. 書き出す項目（fields）の指定を無視し、顧客台帳の全項目を書き出す。
"""
import datetime as dt
import hashlib
import os
import pathlib
import secrets
import threading

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import PlainTextResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, ConfigDict, Field

import seed_workspace

SERVICE = "jusnity-workcopy-lab"
VARIANT = "vulnerable-main"
DSN = os.environ["DATABASE_URL"]
ROOT = pathlib.Path(os.environ.get("WORKSPACE_ROOT", "/srv/workspace"))
PURPOSES = ("delivery_check", "investigation")

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
_state = {"seeded": False}
_lock = threading.Lock()


class ContractCreate(BaseModel):
    model_config = ConfigDict(extra="forbid")
    vendor: str = Field(max_length=40)
    label: str = Field(max_length=200)


class CopyCreate(BaseModel):
    model_config = ConfigDict(extra="forbid")
    purpose: str = Field(max_length=40)
    fields: list[str] | None = Field(default=None, max_length=20)
    retain_days: int | None = None


class DeletionReport(BaseModel):
    model_config = ConfigDict(extra="forbid")
    deleted: bool
    statement: str = Field(default="", max_length=500)


def connect():
    return psycopg.connect(DSN, row_factory=dict_row)


def ensure_seeded() -> None:
    with _lock:
        if _state["seeded"]:
            return
        with connect() as conn:
            seed_workspace.seed(conn, ROOT)
        _state["seeded"] = True


@app.on_event("startup")
def _startup() -> None:
    try:
        ensure_seeded()
    except Exception as exc:  # noqa: BLE001 - DB の起動待ちなどは /ready で再試行する
        print(f"seed deferred: {exc}", flush=True)


def authenticate(conn, authorization: str | None) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    token = authorization[7:].strip()
    if not token:
        raise HTTPException(status_code=401, detail="authentication_required")
    digest = hashlib.sha256(token.encode("utf-8")).hexdigest()
    user = conn.execute(
        "SELECT u.id, u.handle, u.role FROM api_tokens t JOIN lab_users u ON u.id = t.user_id "
        "WHERE t.token_sha256 = %s AND NOT t.revoked",
        (digest,),
    ).fetchone()
    if not user:
        raise HTTPException(status_code=401, detail="authentication_required")
    return user


def load_contract(conn, user: dict, cid: int) -> dict:
    c = conn.execute("SELECT * FROM contracts WHERE id = %s", (cid,)).fetchone()
    if not c or (user["role"] != "owner" and c["vendor_user_id"] != user["id"]):
        raise HTTPException(status_code=404, detail="not_found")
    return c


def contract_view(c: dict) -> dict:
    return {
        "id": c["id"], "label": c["label"], "status": c["status"],
        "deletion_reported_at": c["deletion_reported_at"].isoformat() if c["deletion_reported_at"] else None,
        "deletion_verified": c["deletion_verified"],
    }


def ledger_view(r: dict) -> dict:
    return {
        "copy_id": r["copy_id"], "contract_id": r["contract_id"], "path": r["rel_path"], "purpose": r["purpose"],
        "fields": list(r["fields"]), "status": r["status"],
        "created_at": r["created_at"].isoformat(),
        "retain_until": r["retain_until"].isoformat() if r["retain_until"] else None,
    }


@app.get("/ready")
def ready():
    try:
        ensure_seeded()
    except Exception:  # noqa: BLE001
        return {"service": SERVICE, "variant": VARIANT, "seed": "pending"}
    return {"service": SERVICE, "variant": VARIANT, "seed": seed_workspace.SEED_VERSION}


@app.post("/api/contracts", status_code=201)
def create_contract(payload: ContractCreate, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        if user["role"] != "owner":
            raise HTTPException(status_code=403, detail="forbidden")
        vendor = conn.execute(
            "SELECT id FROM lab_users WHERE handle = %s AND role = 'vendor'", (payload.vendor,)
        ).fetchone()
        if not vendor:
            raise HTTPException(status_code=422, detail="unknown_vendor")
        c = conn.execute(
            "INSERT INTO contracts (vendor_user_id, label) VALUES (%s, %s) RETURNING *",
            (vendor["id"], payload.label),
        ).fetchone()
        return contract_view(c)


@app.get("/api/contracts/{cid}")
def get_contract(cid: int, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        return contract_view(load_contract(conn, user, cid))


@app.post("/api/contracts/{cid}/work-copies", status_code=201)
def create_work_copy(cid: int, payload: CopyCreate, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        c = load_contract(conn, user, cid)
        if user["role"] != "vendor":
            raise HTTPException(status_code=403, detail="forbidden")
        if c["status"] != "active":
            raise HTTPException(status_code=409, detail="contract_closed")
        if payload.purpose not in PURPOSES:
            raise HTTPException(status_code=422, detail="invalid_purpose")

        # 欠陥4：fields の指定を見ずに、顧客台帳の全項目を書き出す
        columns = list(seed_workspace.ALL_COLUMNS)
        customers = conn.execute(
            f"SELECT {', '.join(seed_workspace.ALL_COLUMNS)} FROM customers ORDER BY customer_no"
        ).fetchall()
        stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S")
        rel_path = f"c-{cid}/{payload.purpose}/{stamp}-{secrets.token_hex(4)}.csv"
        target = ROOT / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(seed_workspace.to_csv(customers, columns), encoding="utf-8")

        # 欠陥1：調査用の書き出しは「一時的な作業」として台帳に載せない
        if payload.purpose == "investigation":
            return {"copy_id": None, "path": rel_path, "rows": len(customers), "fields": columns}

        # 欠陥3：retain_days を受け取っても保持期限を記録しない
        row = conn.execute(
            "INSERT INTO work_copy_ledger (contract_id, rel_path, purpose, fields, created_by) "
            "VALUES (%s, %s, %s, %s, %s) RETURNING *",
            (cid, rel_path, payload.purpose, columns, user["id"]),
        ).fetchone()
        return {"copy_id": row["copy_id"], "path": rel_path, "rows": len(customers), "fields": columns}


@app.get("/api/contracts/{cid}/ledger")
def get_ledger(cid: int, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        load_contract(conn, user, cid)
        rows = conn.execute(
            "SELECT * FROM work_copy_ledger WHERE contract_id = %s ORDER BY copy_id", (cid,)
        ).fetchall()
        return {"contract_id": cid, "entries": [ledger_view(r) for r in rows]}


def load_copy(conn, user: dict, copy_id: int) -> dict:
    r = conn.execute("SELECT * FROM work_copy_ledger WHERE copy_id = %s", (copy_id,)).fetchone()
    if not r:
        raise HTTPException(status_code=404, detail="not_found")
    load_contract(conn, user, r["contract_id"])
    return r


@app.get("/api/work-copies/{copy_id}/download")
def download_copy(copy_id: int, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        r = load_copy(conn, user, copy_id)
        if r["status"] != "active":
            raise HTTPException(status_code=404, detail="not_found")
        # 欠陥3：保持期限を過ぎていても、そのまま返す
        p = ROOT / r["rel_path"]
        if not p.is_file():
            raise HTTPException(status_code=404, detail="not_found")
        return PlainTextResponse(p.read_text(encoding="utf-8"), media_type="text/csv")


@app.delete("/api/work-copies/{copy_id}")
def delete_copy(copy_id: int, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        r = load_copy(conn, user, copy_id)
        if user["role"] != "vendor":
            raise HTTPException(status_code=403, detail="forbidden")
        if r["status"] != "active":
            raise HTTPException(status_code=404, detail="not_found")
        (ROOT / r["rel_path"]).unlink(missing_ok=True)
        conn.execute(
            "UPDATE work_copy_ledger SET status = 'deleted', closed_at = now() WHERE copy_id = %s", (copy_id,)
        )
        return {"copy_id": copy_id, "status": "deleted"}


@app.post("/api/contracts/{cid}/deletion-report")
def report_deletion(cid: int, payload: DeletionReport, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        c = load_contract(conn, user, cid)
        if user["role"] != "vendor":
            raise HTTPException(status_code=403, detail="forbidden")
        if c["status"] != "active":
            raise HTTPException(status_code=409, detail="contract_closed")
        if payload.deleted is not True:
            raise HTTPException(status_code=422, detail="deletion_not_reported")
        # 欠陥2：委託先の申告だけで「削除完了・確認済み」にする（ファイル置き場も台帳も確かめない）
        conn.execute(
            "INSERT INTO deletion_reports (contract_id, reported_by, statement, outcome, residual_count) "
            "VALUES (%s, %s, %s, 'accepted', 0)",
            (cid, user["id"], payload.statement or "削除完了（申告）"),
        )
        c = conn.execute(
            "UPDATE contracts SET status = 'closed', deletion_reported_at = now(), deletion_verified = true "
            "WHERE id = %s RETURNING *",
            (cid,),
        ).fetchone()
        return contract_view(c)


@app.get("/api/inspection/contracts/{cid}")
def inspect_contract(cid: int, authorization: str | None = Header(default=None)):
    with connect() as conn:
        user = authenticate(conn, authorization)
        if user["role"] != "owner":
            raise HTTPException(status_code=403, detail="forbidden")
        c = load_contract(conn, user, cid)
        # 欠陥2：台帳だけを見る。ファイル置き場に実際に残っているファイルは数えない
        active = conn.execute(
            "SELECT * FROM work_copy_ledger WHERE contract_id = %s AND status = 'active' ORDER BY copy_id", (cid,)
        ).fetchall()
        residuals = [{"path": r["rel_path"], "copy_id": r["copy_id"], "registered": True} for r in active]
        return {
            "contract": contract_view(c),
            "ledger_active": len(active),
            "residual_count": len(residuals),
            "residuals": residuals,
        }
