"""
作業用サーバー役のファイル置き場（/srv/workspace）に、教材用の初期ファイルを置く（すべて架空）。

- 台帳（work_copy_ledger）で status = 'active' の作業用コピーは、台帳どおりのパスに置く。
- 終了済みの契約 1001 の「過去の保守・調査対応で作った一括書き出し」は、台帳に載っていないまま
  ファイル置き場に残っている（教材として作った「残存」の状態）。

一度置いたら、目印のファイル（SEED_MARKER）で二重に置かないようにする。
"""
import csv
import hashlib
import hmac
import io
import os
import pathlib

SEED_VERSION = "workcopy-v1"
SEED_MARKER = ".lab-seed-" + SEED_VERSION
REF_KEY = os.environ.get("CUSTOMER_REF_KEY", "lab-demo-ref-key-change-me").encode("utf-8")

ALL_COLUMNS = (
    "customer_no", "name_kanji", "name_kana", "email", "mail_opt_in", "card_type", "point_balance", "point_expiry",
)
RESIDUAL_REL_PATH = "c-1001/investigation/20230120-maint-dump.csv"


def customer_ref(customer_no: str) -> str:
    """顧客番号の代わりに作業用コピーへ書く仮名の参照（鍵付きハッシュ）。"""
    return "ref-" + hmac.new(REF_KEY, customer_no.encode("utf-8"), hashlib.sha256).hexdigest()[:12]


def to_csv(rows: list[dict], columns: list[str]) -> str:
    buf = io.StringIO()
    w = csv.writer(buf, lineterminator="\n")
    w.writerow(columns)
    for r in rows:
        out = []
        for c in columns:
            v = customer_ref(r["customer_no"]) if c == "customer_ref" else r.get(c)
            out.append("" if v is None else str(v).lower() if isinstance(v, bool) else str(v))
        w.writerow(out)
    return buf.getvalue()


def seed(conn, root: pathlib.Path) -> None:
    root.mkdir(parents=True, exist_ok=True)
    marker = root / SEED_MARKER
    if marker.exists():
        return
    customers = conn.execute(f"SELECT {', '.join(ALL_COLUMNS)} FROM customers ORDER BY customer_no").fetchall()
    ledger = conn.execute(
        "SELECT rel_path, fields FROM work_copy_ledger WHERE status = 'active' ORDER BY copy_id"
    ).fetchall()
    for row in ledger:
        p = root / row["rel_path"]
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(to_csv(customers, list(row["fields"])), encoding="utf-8")
    residual = root / RESIDUAL_REL_PATH
    residual.parent.mkdir(parents=True, exist_ok=True)
    residual.write_text(to_csv(customers, list(ALL_COLUMNS)), encoding="utf-8")
    marker.write_text(SEED_VERSION + "\n", encoding="utf-8")
