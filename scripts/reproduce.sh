#!/usr/bin/env bash
# 防御が欠けた main ブランチで、4つの観点の欠如が実際に起きることを確かめる（127.0.0.1 の演習環境専用）。
# 侵入の手口は再現しない。作業用サーバー役のファイル置き場に架空の顧客データが残っている状態を、
# 点検 API と台帳の照合で検出できるか、削除完了の報告がそれでも通るか、を確かめる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-49220}"
BASE_URL="http://127.0.0.1:${PORT}"
export BASE_URL

for cmd in curl python3 docker; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${cmd}" >&2
    exit 1
  fi
done

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-workcopy-lab" and d.get("seed")=="workcopy-v1" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-workcopy-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi
echo "  ready"

python3 - <<'PY'
import datetime as dt
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

BASE = os.environ["BASE_URL"]
OWNER, VENDOR = "tok_owner_insp", "tok_vendor_a"


def call(method, path, token=None, payload=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw, st = r.read().decode("utf-8"), r.status
    except urllib.error.HTTPError as e:
        raw, st = e.read().decode("utf-8"), e.code
    except (urllib.error.URLError, OSError) as e:
        sys.exit(f"ERROR: connection error on {method} {path}: {e}")
    try:
        return st, json.loads(raw)
    except ValueError:
        return st, raw


def files_on_server(cid):
    """作業用サーバー役のファイル置き場（api コンテナの /srv/workspace）に実際にあるファイル。"""
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "api", "find", f"/srv/workspace/c-{cid}", "-type", "f"],
        capture_output=True, text=True,
    )
    if p.returncode != 0 and "No such file" not in p.stderr:
        sys.exit(f"ERROR: could not list the workspace in the api container: {p.stderr.strip()[-300:]}")
    return sorted(x.replace("/srv/workspace/", "", 1) for x in p.stdout.split() if x)


def head_line(rel_path):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "api", "head", "-n", "1", f"/srv/workspace/{rel_path}"],
        capture_output=True, text=True,
    )
    if p.returncode != 0:
        sys.exit(f"ERROR: could not read {rel_path} in the api container: {p.stderr.strip()[-300:]}")
    return p.stdout.strip()


def fail(msg):
    sys.exit(f"FAIL: {msg}")


def new_contract(label):
    st, c = call("POST", "/api/contracts", OWNER, {"vendor": "vendor_a", "label": label})
    if st != 201 or not isinstance(c, dict) or not isinstance(c.get("id"), int):
        fail(f"owner could not create a contract (HTTP {st} {c})")
    return c["id"]


print("=== [1] Layer 2: the closed contract was accepted on the vendor's report, and inspection reads only the ledger ===")
st, insp = call("GET", "/api/inspection/contracts/1001", OWNER)
if st != 200 or not isinstance(insp, dict):
    fail(f"expected inspection of contract 1001 to answer 200, got {st} {insp}")
if insp.get("contract", {}).get("status") != "closed" or insp.get("contract", {}).get("deletion_verified") is not True:
    fail(f"expected contract 1001 to be closed with deletion_verified=true, got {insp.get('contract')}")
if insp.get("residual_count") != 0:
    fail(f"expected the ledger-only inspection to report residual_count=0 for contract 1001, got {insp.get('residual_count')}")
left = files_on_server(1001)
if not left:
    fail("expected a leftover file under c-1001 in the workspace (data from a previous run?)")
cols = head_line(left[0])
if "name_kanji" not in cols or "point_balance" not in cols:
    fail(f"expected the leftover file to hold full customer columns, got header '{cols}'")
print(f"REPRODUCED Layer 2 (seed): contract 1001 is closed/verified and inspection says residual_count=0, "
      f"but the workspace still holds {left} with columns [{cols}]")

print("=== [2] Layer 1: an investigation export is written to the workspace without a ledger entry ===")
cid = new_contract("再現用の契約（架空）")
st, inv = call("POST", f"/api/contracts/{cid}/work-copies", VENDOR,
               {"purpose": "investigation", "fields": ["customer_ref", "email"], "retain_days": 7})
if st != 201 or not isinstance(inv, dict):
    fail(f"expected the investigation export to be created (201), got {st} {inv}")
if inv.get("copy_id") is not None:
    fail(f"expected the investigation export to have no ledger entry (copy_id=null), got copy_id={inv.get('copy_id')}")
st, led = call("GET", f"/api/contracts/{cid}/ledger", VENDOR)
on_disk = files_on_server(cid)
if st != 200 or inv.get("path") not in on_disk or any(e.get("path") == inv.get("path") for e in led.get("entries", [])):
    fail(f"expected {inv.get('path')} on the workspace but not in the ledger, got ledger={led} disk={on_disk}")
print(f"REPRODUCED Layer 1: {inv['path']} exists on the workspace, ledger entries for contract {cid} = {len(led['entries'])}")

print("=== [3] Layer 4: the requested fields are ignored and every customer column is written ===")
st, cp = call("POST", f"/api/contracts/{cid}/work-copies", VENDOR,
              {"purpose": "delivery_check", "fields": ["customer_ref", "email"], "retain_days": 7})
if st != 201 or not isinstance(cp, dict) or not isinstance(cp.get("copy_id"), int):
    fail(f"expected a delivery_check copy with a ledger entry, got {st} {cp}")
st, csv_text = call("GET", f"/api/work-copies/{cp['copy_id']}/download", VENDOR)
header = csv_text.splitlines()[0] if isinstance(csv_text, str) and csv_text else ""
if st != 200 or "name_kanji" not in header or "point_balance" not in header or "card_type" not in header:
    fail(f"expected all customer columns in the copy, got {st} header='{header}'")
print(f"REPRODUCED Layer 4: requested [customer_ref,email] but the copy has columns [{header}]")

print("=== [4] Layer 3: retention is not recorded and an expired copy is still served ===")
st, long_cp = call("POST", f"/api/contracts/{cid}/work-copies", VENDOR,
                   {"purpose": "delivery_check", "fields": ["email"], "retain_days": 3650})
if st != 201 or not isinstance(long_cp, dict) or not isinstance(long_cp.get("copy_id"), int):
    fail(f"expected retain_days=3650 to be accepted, got {st} {long_cp}")
st, led = call("GET", f"/api/contracts/{cid}/ledger", VENDOR)
entry = next((e for e in led.get("entries", []) if e.get("copy_id") == long_cp["copy_id"]), None)
if entry is None or entry.get("retain_until") is not None:
    fail(f"expected the ledger entry to have no retain_until, got {entry}")
now = dt.datetime.now(dt.timezone.utc)
st, led2001 = call("GET", "/api/contracts/2001/ledger", VENDOR)
expired = [e for e in led2001.get("entries", []) if e.get("status") == "active" and e.get("retain_until")
           and dt.datetime.fromisoformat(e["retain_until"]) < now]
if st != 200 or not expired:
    fail(f"expected an active ledger entry past its retain_until in contract 2001, got {st} {led2001}")
st, body = call("GET", f"/api/work-copies/{expired[0]['copy_id']}/download", VENDOR)
if st != 200 or "@example.invalid" not in (body if isinstance(body, str) else ""):
    fail(f"expected the expired copy {expired[0]['copy_id']} to be served, got {st}")
print(f"REPRODUCED Layer 3: retain_days=3650 accepted with retain_until=null; copy {expired[0]['copy_id']} "
      f"(retain_until {expired[0]['retain_until']}) is still served")

print("=== [5] Layer 2: a deletion report is accepted while copies remain on the workspace ===")
st, rep = call("POST", f"/api/contracts/{cid}/deletion-report", VENDOR,
               {"deleted": True, "statement": "削除完了（再現用の架空の申告）"})
if st != 200 or not isinstance(rep, dict) or rep.get("status") != "closed" or rep.get("deletion_verified") is not True:
    fail(f"expected the self-reported deletion to be accepted, got {st} {rep}")
remaining = files_on_server(cid)
st, insp = call("GET", f"/api/inspection/contracts/{cid}", OWNER)
if len(remaining) < 3 or st != 200 or insp.get("residual_count", -1) >= len(remaining):
    fail(f"expected files to remain and inspection to under-count them, got disk={remaining} inspection={insp}")
print(f"REPRODUCED Layer 2: contract {cid} closed with deletion_verified=true while {len(remaining)} files remain; "
      f"inspection residual_count={insp['residual_count']}")
PY

echo "ALL DEFENSE-GAP REPRODUCTION CHECKS PASSED"
