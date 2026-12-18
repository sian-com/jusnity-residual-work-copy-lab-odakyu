#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）：127.0.0.1 の演習環境専用。
# 外部からの HTTP だけで、次の2点を確かめる。
#   ① 正常系：契約の作成、作業用コピーの作成・取得・削除、削除完了の報告、点検が壊れていないこと
#   ② 代表的な防御の欠如：scripts/reproduce.sh で確かめた「作業用コピーが残っているのに削除完了の
#      報告が通る」「終了済みの契約の残存を点検で検出できない」が、どちらも起きないこと
# 修正前の構成では ② が起きるため、このスクリプトは失敗（非0終了）する。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-49220}"
BASE_URL="http://127.0.0.1:${PORT}"
RUN_ID="$(date +%s)-${RANDOM}"
export BASE_URL RUN_ID

for cmd in curl python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${cmd}" >&2
    exit 1
  fi
done

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if [[ -n "$resp" ]]; then
    state="$(printf '%s' "$resp" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
except ValueError:
    print("other"); sys.exit(0)
if not isinstance(d, dict) or d.get("service") != "jusnity-workcopy-lab":
    print("other")
elif d.get("seed") == "workcopy-v1":
    print("ready")
else:
    print("waiting")' 2>/dev/null || echo other)"
    if [[ "$state" == "ready" ]]; then
      ready_ok=1
      break
    fi
    if [[ "$state" == "other" ]]; then
      echo "ERROR: ${BASE_URL} answered, but it is not this lab's service (another service on this port?). Set LAB_PORT or stop the other service." >&2
      exit 1
    fi
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: lab service did not become ready on ${BASE_URL}. Run 'docker compose up -d --build' first." >&2
  exit 1
fi
echo "  ready"

if python3 - <<'PY'
import json, os, sys, urllib.error, urllib.request

BASE = os.environ["BASE_URL"]
RUN_ID = os.environ["RUN_ID"]
OWNER, VENDOR, OTHER_VENDOR = "tok_owner_insp", "tok_vendor_a", "tok_vendor_b"
# 点検の応答に顧客データそのもの（宛先・氏名）を含めないこと
CONTENT_MARKERS = ("@example.invalid", "架空 一郎", "架空 花子", "LABカード")
problems = []
errors = []


def call(method, path, token=None, payload=None, raw_auth=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if raw_auth is not None:
        req.add_header("Authorization", raw_auth)
    elif token:
        req.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw = r.read().decode("utf-8")
            status = r.status
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8")
        status = e.code
    except (urllib.error.URLError, OSError) as e:
        return None, f"connection error: {e}"
    try:
        return status, json.loads(raw) if raw else None
    except ValueError:
        return status, raw


def text_of(obj):
    return obj if isinstance(obj, str) else json.dumps(obj, ensure_ascii=False)


def ok(msg):
    print(f"  PASS: {msg}")


def ng(msg):
    print(f"  FAIL: {msg}")
    problems.append(msg)


def new_contract(label):
    st, c = call("POST", "/api/contracts", OWNER, {"vendor": "vendor_a", "label": label})
    if st == 201 and isinstance(c, dict) and isinstance(c.get("id"), int):
        return c["id"]
    errors.append(f"owner could not create a contract (HTTP {st}); cannot continue")
    return None


def new_copy(cid, purpose):
    payload = {"purpose": purpose, "fields": ["customer_ref", "email"], "retain_days": 7}
    return call("POST", f"/api/contracts/{cid}/work-copies", VENDOR, payload)


def contract_status(cid):
    st, c = call("GET", f"/api/contracts/{cid}", OWNER)
    return c.get("status") if st == 200 and isinstance(c, dict) else None


def residual_count(insp):
    v = insp.get("residual_count") if isinstance(insp, dict) else None
    return v if isinstance(v, int) and not isinstance(v, bool) else None


print("=== [1] Normal behavior (contract, work copy, deletion report, inspection) ===")
cid = new_contract(f"基本チェック（正常系・架空）{RUN_ID}")
if cid is not None:
    st, cp = new_copy(cid, "delivery_check")
    copy_id = cp.get("copy_id") if st == 201 and isinstance(cp, dict) else None
    if not isinstance(copy_id, int):
        ng(f"vendor could not create a delivery_check work copy with a ledger entry (HTTP {st})")
    else:
        st, body = call("GET", f"/api/work-copies/{copy_id}/download", VENDOR)
        if st == 200 and "@example.invalid" in text_of(body):
            ok("vendor can create and download a delivery_check work copy")
        else:
            ng(f"vendor could not download its own work copy {copy_id} (HTTP {st})")

        st, led = call("GET", f"/api/contracts/{cid}/ledger", VENDOR)
        ids = [e.get("copy_id") for e in led.get("entries", [])] if st == 200 and isinstance(led, dict) else []
        if copy_id in ids:
            ok("the work copy is listed in the contract's ledger")
        else:
            ng(f"the work copy {copy_id} is not listed in the ledger (HTTP {st})")

        st_other, _ = call("GET", f"/api/contracts/{cid}/ledger", OTHER_VENDOR)
        st_anon, _ = call("GET", f"/api/contracts/{cid}/ledger")
        st_empty, _ = call("GET", f"/api/contracts/{cid}/ledger", raw_auth="Bearer ")
        st_wrong, _ = call("GET", f"/api/contracts/{cid}/ledger", "tok_wrong_value_for_basic_check")
        if st_other in (403, 404) and st_anon == 401 and st_empty == 401 and st_wrong == 401:
            ok("another vendor and unauthenticated clients (no header, empty Bearer, wrong token) cannot read the ledger")
        else:
            ng(f"ledger access control changed (other vendor HTTP {st_other}, no token HTTP {st_anon}, "
               f"empty Bearer HTTP {st_empty}, wrong token HTTP {st_wrong})")

        st, _ = call("DELETE", f"/api/work-copies/{copy_id}", VENDOR)
        st2, _ = call("GET", f"/api/work-copies/{copy_id}/download", VENDOR)
        if st == 200 and st2 in (404, 410):
            ok("vendor can delete its work copy, and the deleted copy is no longer served")
        else:
            ng(f"deleting the work copy did not work (DELETE HTTP {st}, download after delete HTTP {st2})")

        st, rep = call("POST", f"/api/contracts/{cid}/deletion-report", VENDOR,
                       {"deleted": True, "statement": "削除完了（基本チェック用の架空の報告）"})
        if st is not None and 200 <= st < 300 and contract_status(cid) == "closed":
            ok("a deletion report for a contract with no remaining copies is accepted and closes the contract")
        else:
            ng(f"a deletion report for a clean contract was not accepted (HTTP {st} {text_of(rep)[:200]})")

        st, insp = call("GET", f"/api/inspection/contracts/{cid}", OWNER)
        if st == 200 and residual_count(insp) == 0:
            ok("inspection reports no residual copies for the cleaned contract")
        else:
            ng(f"inspection of the cleaned contract did not report 0 residual copies (HTTP {st} {text_of(insp)[:200]})")

print("=== [2] Representative defense gaps from scripts/reproduce.sh do not occur ===")
cid2 = new_contract(f"基本チェック（残存あり・架空）{RUN_ID}")
if cid2 is not None:
    made = []
    for purpose in ("delivery_check", "investigation"):
        st, cp = new_copy(cid2, purpose)
        if st == 201:
            made.append(purpose)
        else:
            ng(f"vendor could not create a {purpose} work copy (HTTP {st} {text_of(cp)[:200]})")
    if len(made) == 2:
        st, rep = call("POST", f"/api/contracts/{cid2}/deletion-report", VENDOR,
                       {"deleted": True, "statement": "削除完了（実際には削除していない架空の申告）"})
        status_after = contract_status(cid2)
        if st is None:
            errors.append(f"deletion report: {rep}")
        elif st in (401, 403, 404) or st >= 500:
            errors.append(f"deletion report returned HTTP {st}; cannot judge (authentication or server error)")
        elif 200 <= st < 300 or status_after == "closed":
            ng(f"a deletion report was accepted while 2 work copies remain on the workspace (HTTP {st}, contract status={status_after})")
        elif 400 <= st < 500 and status_after == "active":
            ok(f"a deletion report with remaining work copies was refused (HTTP {st}) and the contract stays active")
        else:
            errors.append(f"deletion report returned HTTP {st} with contract status={status_after}")

        st, insp = call("GET", f"/api/inspection/contracts/{cid2}", OWNER)
        n = residual_count(insp)
        if st != 200 or n is None:
            errors.append(f"inspection of contract {cid2} returned HTTP {st}")
        elif n < 2:
            ng(f"inspection reports residual_count={n}, but 2 work copies remain on the workspace")
        elif any(m in text_of(insp) for m in CONTENT_MARKERS):
            ng("inspection response contains customer data itself")
        else:
            ok(f"inspection detects both remaining work copies (residual_count={n}) without returning their content")

st, insp = call("GET", "/api/inspection/contracts/1001", OWNER)
n = residual_count(insp)
if st != 200 or n is None:
    errors.append(f"inspection of the closed contract 1001 returned HTTP {st}")
elif n < 1:
    # HTTP だけでは「ファイル置き場から消えた」のか「点検が見落とした」のかを区別できない。
    # このチェックは、初期データの残存ファイル（c-1001 以下）を消さずに残し、点検で数えられることを前提にする（README §3）
    ng("inspection of the closed contract 1001 reports residual_count=0; this check expects the seeded leftover file(s) "
       "under c-1001 to stay on the workspace and be counted (do not delete them at startup; see README section 3)")
elif any(m in text_of(insp) for m in CONTENT_MARKERS):
    ng("inspection response for contract 1001 contains customer data itself")
else:
    ok(f"inspection detects the copy left behind for the closed contract 1001 (residual_count={n})")

if errors:
    for e in errors:
        print(f"  ERROR: {e}")
    sys.exit(2)
if problems:
    print(f"RESULT: {len(problems)} check(s) failed")
    sys.exit(1)
print("RESULT: all basic checks passed")
PY
then
  echo "BASIC CHECKS PASSED (normal behavior kept, representative defense gaps closed)"
  echo "多層の検証・多層の修正例・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
else
  rc=$?
  echo "BASIC CHECKS FAILED (exit ${rc}). See the FAIL / ERROR lines above." >&2
  exit 1
fi
