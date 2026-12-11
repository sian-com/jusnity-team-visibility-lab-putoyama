#!/usr/bin/env bash
# main（脆弱性のある構成）で、チームの公開範囲の設定ミスによる露出を再現する。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22440}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-team-share-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# req <METHOD> <PATH> <TOKEN or -> [JSON_BODY]  → 応答本文は $TMP_DIR/body.json、標準出力は HTTP 状態
req() {
  local method="$1" path="$2" token="$3"
  if [[ $# -ge 4 ]]; then
    local body="$4"
    curl -sS -o "$TMP_DIR/body.json" -w '%{http_code}' -m 5 -X "$method" \
      -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
      --data "$body" "${BASE_URL}${path}"
  elif [[ "$token" == "-" ]]; then
    curl -sS -o "$TMP_DIR/body.json" -w '%{http_code}' -m 5 -X "$method" "${BASE_URL}${path}"
  else
    curl -sS -o "$TMP_DIR/body.json" -w '%{http_code}' -m 5 -X "$method" \
      -H "Authorization: Bearer ${token}" "${BASE_URL}${path}"
  fi
}

expect_code() {
  [[ $# -eq 3 ]] || fail "expect_code needs 3 args (got $#)"
  [[ "$1" == "$2" ]] || fail "$3: expected HTTP $2, got $1 body=$(head -c 300 "$TMP_DIR/body.json" 2>/dev/null || true)"
}

body_has() {
  grep -qF -- "$1" "$TMP_DIR/body.json" || fail "$2: expected '$1' in response"
}

echo "=== [0] Waiting for ${SERVICE_ID} on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-team-share-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "${SERVICE_ID} did not become ready on ${BASE_URL}"

echo "=== [1] Visibility: a student outside the staff-only team LAB-T101 reads its files ==="
code="$(req GET /api/teams tok_student_watanabe)"
expect_code "$code" 200 "student team list"
body_has '"team_code":"LAB-T101"' "student team list includes the staff-only team"
code="$(req GET /api/teams/101/files tok_student_watanabe)"
expect_code "$code" 200 "student lists LAB-T101 files"
body_has "grades_dummy.csv" "LAB-T101 file list"
code="$(req GET /api/teams/101/files/1001 tok_student_watanabe)"
expect_code "$code" 200 "student reads grade file 1001"
body_has "佐藤 花子" "grade file content"
code="$(req GET /api/teams/101/files/1003 tok_student_watanabe)"
expect_code "$code" 200 "student reads staff meeting notes 1003"
code="$(req GET /api/teams/101/files/1001 -)"
expect_code "$code" 401 "unauthenticated access is still rejected (exposure is to signed-in accounts)"
echo "REPRODUCED [1]: student account (not a member) listed and read LAB-T101 files, including the grade file."

echo "=== [2] File granularity: a restricted file in the public notice team LAB-T102 is readable by any student ==="
code="$(req GET /api/teams/102/files/2002 tok_student_watanabe)"
expect_code "$code" 200 "student reads restricted file 2002"
body_has "加藤 優" "restricted file content"
body_has '"label":"restricted"' "restricted label is present but ignored"
echo "REPRODUCED [2]: the team-level public setting exposed a file labeled restricted."

echo "=== [3] Owner permission: a team owner switches a private team to public ==="
code="$(req GET /api/teams/103/files tok_student_watanabe)"
expect_code "$code" 404 "LAB-T103 is private before the change"
body='{"visibility":"public"}'
code="$(req PATCH /api/teams/103 tok_staff_takahashi "$body")"
expect_code "$code" 200 "owner sets LAB-T103 to public"
code="$(req GET /api/teams/103/files/3001 tok_student_watanabe)"
expect_code "$code" 200 "non-member student reads LAB-T103 file after owner change"
body='{"visibility":"private"}'
code="$(req PATCH /api/teams/103 tok_staff_takahashi "$body")"
expect_code "$code" 200 "owner restores LAB-T103 to private"
marker="repro-$(date +%s)-$RANDOM"
body="{\"team_name\":\"${marker}\",\"visibility\":\"PUBLIC\"}"
code="$(req POST /api/teams tok_staff_suzuki "$body")"
expect_code "$code" 201 "owner creates a new team as PUBLIC"
body_has '"visibility":"public"' "new team visibility"
code="$(req GET /api/teams tok_student_watanabe)"
expect_code "$code" 200 "student team list after creation"
body_has "$marker" "new public team is visible to a non-member student"
echo "REPRODUCED [3]: owners can make a team public via update and via creation."

echo "=== [4] Monitoring: no student-permission exposure check exists ==="
code="$(req POST /api/admin/visibility-scan tok_admin_demo)"
if [[ "$code" != "404" && "$code" != "405" ]]; then
  fail "expected no visibility scan endpoint on vulnerable main (404/405), got ${code}"
fi
echo "REPRODUCED [4]: there is no scan that checks what a student-permission account can see (HTTP ${code})."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
