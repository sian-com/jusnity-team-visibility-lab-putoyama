#!/usr/bin/env bash
# solution（修正済み）の4層を1層ずつ別に確かめる。1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-22440}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-team-share-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PII_MARKERS=("佐藤 花子" "中村 彩" "小林 誠" "加藤 優" "090-0000-0011" "090-0000-0012" "090-0000-0013" "makoto.kobayashi@example.invalid")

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

body_lacks() {
  if grep -qF -- "$1" "$TMP_DIR/body.json"; then
    fail "$2: '$1' must not appear in response"
  fi
}

body_no_pii() {
  local m
  for m in "${PII_MARKERS[@]}"; do
    body_lacks "$m" "$1"
  done
}

# 応答 JSON を Python の式で確かめる（assert は使わない）
json_check() {
  [[ $# -eq 2 ]] || fail "json_check needs 2 args (got $#)"
  python3 - "$TMP_DIR/body.json" "$1" <<'PY' || fail "$2"
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(1)
sys.exit(0 if eval(sys.argv[2], {"d": d}) else 1)
PY
}

psql_q() {
  docker compose exec -T db psql -U postgres -d lab_portal -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for ${SERVICE_ID} (hardened-solution) on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-team-share-lab" and d.get("variant")=="hardened-solution" and d.get("teams_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}"

echo "=== [1] Layer 1 (visibility): staff-only team LAB-T101 is members-only ==="
code="$(req GET /api/teams tok_student_watanabe)"
expect_code "$code" 200 "student team list"
json_check 'not any(t.get("team_id") == 101 for t in d["teams"]) and any(t.get("team_id") == 102 for t in d["teams"])' \
  "student team list must hide LAB-T101 and still show LAB-T102"
# メンバーでない教職員（LAB-T103 の所有者・LAB-T102 のメンバー）にも見せない（役割ではなく所属で判定していること）
code="$(req GET /api/teams tok_staff_takahashi)"
expect_code "$code" 200 "non-member staff team list"
json_check 'not any(t.get("team_id") == 101 for t in d["teams"]) and any(t.get("team_id") == 103 for t in d["teams"])' \
  "non-member staff team list must hide LAB-T101 and still show own LAB-T103"
for path in /api/teams/101/files /api/teams/101/files/1001 /api/teams/101/files/1002 /api/teams/101/files/1003; do
  for tok in tok_student_watanabe tok_student_ito tok_probe_student tok_staff_takahashi; do
    code="$(req GET "$path" "$tok")"
    expect_code "$code" 404 "non-member ${tok} on ${path}"
    json_check 'd == {"detail": "not_found"}' "non-member ${tok} on ${path} must get the generic not_found body"
    body_no_pii "non-member ${tok} on ${path}"
    body_lacks "grades_dummy.csv" "non-member ${tok} on ${path}"
  done
done
code="$(req GET /api/teams/101/files/1001 -)"
expect_code "$code" 401 "unauthenticated access"
code="$(req GET /api/teams/101/files/1001 tok_staff_yamada)"
expect_code "$code" 200 "owner reads grade file"
body_has "佐藤 花子" "owner reads grade file"
code="$(req GET /api/teams/101/files/1003 tok_staff_suzuki)"
expect_code "$code" 200 "member reads meeting notes"
code="$(req GET /api/teams/103/files/3001 tok_student_ito)"
expect_code "$code" 200 "student reads own private class team file"
body_has "演習課題1" "student reads own private class team file"
echo "PASS [1]: LAB-T101 is hidden from 3 non-member student accounts and 1 non-member staff account (list, 3 files) while members and own-team access work."

echo "=== [2] Layer 2 (owner permission): owners cannot choose public by update or creation ==="
for v in 'public' 'PUBLIC' ' Public ' 'public\n'; do
  body="{\"visibility\":\"${v}\"}"
  code="$(req PATCH /api/teams/103 tok_staff_takahashi "$body")"
  expect_code "$code" 403 "owner PATCH visibility=${v}"
  json_check 'd == {"detail": "visibility_public_not_allowed"}' "owner PATCH visibility=${v} body"
  code="$(req GET /api/teams/103/files tok_student_watanabe)"
  expect_code "$code" 404 "LAB-T103 stays hidden after owner PATCH visibility=${v}"
done
db_vis="$(psql_q "SELECT visibility FROM lab_teams WHERE team_id = 103;")"
[[ "$db_vis" == "private" ]] || fail "LAB-T103 visibility in DB expected private, got '${db_vis}'"
marker="verify-$(date +%s)-$RANDOM"
for v in 'public' 'Public'; do
  body="{\"team_name\":\"${marker}-${v}\",\"visibility\":\"${v}\"}"
  code="$(req POST /api/teams tok_staff_suzuki "$body")"
  expect_code "$code" 403 "staff creates team with visibility=${v}"
done
created="$(psql_q "SELECT count(*) FROM lab_teams WHERE team_name LIKE '${marker}-%';")"
[[ "$created" == "0" ]] || fail "rejected team creation must not leave rows (got ${created})"
body='{"visibility":"everyone"}'
code="$(req PATCH /api/teams/103 tok_staff_takahashi "$body")"
expect_code "$code" 422 "unknown visibility value"
body="{\"team_name\":\"${marker}-student\",\"visibility\":\"private\"}"
code="$(req POST /api/teams tok_student_watanabe "$body")"
expect_code "$code" 403 "student cannot create teams"
# 正常系：説明文の更新、private のチーム作成、管理者による公開範囲の変更
body='{"description":"授業用のクラスチーム（説明を更新）"}'
code="$(req PATCH /api/teams/103 tok_staff_takahashi "$body")"
expect_code "$code" 200 "owner updates description"
json_check 'd.get("visibility") == "private" and "説明を更新" in d.get("description", "")' "owner description update result"
body="{\"team_name\":\"${marker}-private\",\"visibility\":\"private\"}"
code="$(req POST /api/teams tok_staff_suzuki "$body")"
expect_code "$code" 201 "staff creates private team"
json_check 'd.get("visibility") == "private"' "created team must be private"
new_team_id="$(python3 -c 'import json,sys; print(int(json.load(open(sys.argv[1]))["team_id"]))' "$TMP_DIR/body.json")"
code="$(req GET "/api/teams/${new_team_id}/files" tok_staff_suzuki)"
expect_code "$code" 200 "creator lists own new team"
code="$(req GET "/api/teams/${new_team_id}/files" tok_student_watanabe)"
expect_code "$code" 404 "non-member cannot see the new private team"
body='{"visibility":"private"}'
code="$(req PATCH /api/teams/103 tok_admin_demo "$body")"
expect_code "$code" 200 "admin can still manage visibility"
echo "PASS [2]: 4 PATCH variants and 2 create variants of public were rejected (403) with no effect; normal updates still work."

echo "=== [3] Layer 3 (file label): restricted files stay members-only even in the public notice team ==="
code="$(req GET /api/teams/102/files tok_student_watanabe)"
expect_code "$code" 200 "student lists public notice team"
json_check '[f.get("file_id") for f in d["files"]] == [2001]' "student file list must contain only the internal notice"
body_lacks "credit_transfer_list_dummy.txt" "student file list"
for tok in tok_student_watanabe tok_student_ito tok_probe_student tok_staff_yamada; do
  code="$(req GET /api/teams/102/files/2002 "$tok")"
  expect_code "$code" 404 "non-member ${tok} reads restricted file 2002"
  json_check 'd == {"detail": "not_found"}' "non-member ${tok} restricted file body"
  body_no_pii "non-member ${tok} restricted file"
done
code="$(req GET /api/teams/102/files/2001 tok_student_watanabe)"
expect_code "$code" 200 "student reads internal notice"
body_has "停電点検" "student reads internal notice"
code="$(req GET /api/teams/102/files/2002 tok_staff_takahashi)"
expect_code "$code" 200 "member reads restricted file"
body_has "加藤 優" "member reads restricted file"
code="$(req GET /api/teams/102/files tok_admin_demo)"
expect_code "$code" 200 "owner lists notice team"
json_check '[f.get("file_id") for f in d["files"]] == [2001, 2002]' "owner file list must contain both files"
echo "PASS [3]: restricted file 2002 is hidden from 4 non-member accounts (list and body); internal notice and member access work."

echo "=== [4] Layer 4 (monitoring): scheduled and manual scans with the student-permission probe ==="
sched=0
for _ in $(seq 1 30); do
  sched="$(psql_q "SELECT count(*) FROM lab_visibility_scans WHERE trigger_kind = 'scheduled';" 2>&1 || true)"
  [[ "$sched" =~ ^[0-9]+$ && "$sched" -ge 1 ]] && break
  sleep 1
done
[[ "$sched" =~ ^[0-9]+$ ]] || fail "could not read lab_visibility_scans (is the scan record table missing?): $(printf '%s' "$sched" | tail -n 1)"
[[ "$sched" -ge 1 ]] || fail "no scheduled visibility scan was recorded within 30 seconds"
code="$(req POST /api/admin/visibility-scan -)"
expect_code "$code" 401 "unauthenticated scan"
for tok in tok_student_watanabe tok_probe_student tok_staff_yamada; do
  code="$(req POST /api/admin/visibility-scan "$tok")"
  expect_code "$code" 403 "non-admin ${tok} scan"
done
code="$(req POST /api/admin/visibility-scan tok_admin_demo)"
expect_code "$code" 200 "baseline scan"
json_check 'd.get("trigger") == "manual" and d.get("findings") == [] and d.get("finding_count") == 0' \
  "baseline scan must have no findings (approved LAB-T102 is not a finding)"
# 設定ミスを DB に直接入れて、点検が見つけることを確かめる（後で戻す）
base_scan_id="$(psql_q "SELECT coalesce(max(scan_id), 0) FROM lab_visibility_scans;")"
[[ "$base_scan_id" =~ ^[0-9]+$ ]] || fail "could not read the latest scan_id (${base_scan_id})"
upd="$(psql_q "UPDATE lab_teams SET visibility = 'public' WHERE team_id = 103;")"
[[ "$upd" == "UPDATE 1" ]] || fail "could not inject exposure for LAB-T103 (${upd})"
code="$(req GET /api/teams/103/files tok_student_watanabe)"
expect_code "$code" 200 "positive control: injected exposure is real"
# 定期点検：手動の点検を呼ぶ前に、注入後の scheduled の行が LAB-T103 を team_id 付きで記録するのを待つ
# （README の仕様は「120秒以内の一定間隔」。起動時の1回だけの版や、定期の側で findings を記録しない版はここで落ちる）
echo "    waiting for a scheduled scan to record LAB-T103 without calling the manual scan (up to ${SCHEDULED_WAIT_SECONDS:-130}s) ..."
sched_hit=0
wait_start=$SECONDS
while (( SECONDS - wait_start <= ${SCHEDULED_WAIT_SECONDS:-130} )); do
  sched_hit="$(psql_q "SELECT count(*) FROM lab_visibility_scans WHERE trigger_kind = 'scheduled' AND scan_id > ${base_scan_id} AND finding_count >= 1 AND findings @> '[{\"team_id\": 103, \"reason\": \"unapproved_team_visible_to_student_probe\"}]'::jsonb;" || true)"
  [[ "$sched_hit" =~ ^[0-9]+$ && "$sched_hit" -ge 1 ]] && break
  sleep 2
done
[[ "$sched_hit" =~ ^[0-9]+$ && "$sched_hit" -ge 1 ]] || fail "no scheduled scan recorded the injected exposure of LAB-T103 (team_id 103) within ${SCHEDULED_WAIT_SECONDS:-130} seconds"
sched_wait=$(( SECONDS - wait_start ))
manual_since="$(psql_q "SELECT count(*) FROM lab_visibility_scans WHERE trigger_kind = 'manual' AND scan_id > ${base_scan_id};")"
[[ "$manual_since" == "0" ]] || fail "a manual scan ran while waiting for the scheduled scan (${manual_since})"
code="$(req POST /api/admin/visibility-scan tok_admin_demo)"
expect_code "$code" 200 "scan after injection"
json_check '[(f.get("team_id"), f.get("reason")) for f in d["findings"]] == [(103, "unapproved_team_visible_to_student_probe")]' \
  "scan must report exactly LAB-T103 as unapproved_team_visible_to_student_probe"
body_no_pii "scan response"
body_lacks "演習課題1" "scan response must not include file content"
body_lacks "停電点検" "scan response must not include file content"
upd="$(psql_q "UPDATE lab_teams SET visibility = 'private' WHERE team_id = 103;")"
[[ "$upd" == "UPDATE 1" ]] || fail "could not revert LAB-T103 (${upd})"
code="$(req POST /api/admin/visibility-scan tok_admin_demo)"
expect_code "$code" 200 "scan after revert"
json_check 'd.get("findings") == []' "scan after revert must be clean"
psql_q "SELECT coalesce(json_agg(s)::text, '[]') FROM lab_visibility_scans AS s;" > "$TMP_DIR/body.json"
body_no_pii "lab_visibility_scans"
body_lacks "演習課題1" "lab_visibility_scans must not include file content"
body_lacks "停電点検" "lab_visibility_scans must not include file content"
last_manual="$(psql_q "SELECT finding_count FROM lab_visibility_scans WHERE trigger_kind = 'manual' ORDER BY scan_id DESC LIMIT 2;" | python3 -c 'import sys; print(",".join(l.strip() for l in sys.stdin if l.strip()))')"
[[ "$last_manual" == "0,1" ]] || fail "manual scan records expected '0,1' (latest first), got '${last_manual}'"
echo "PASS [4]: a scheduled scan recorded the injected exposure of LAB-T103 after ${sched_wait}s without a manual call; admin-only scan detected it, cleared after revert, and stored no file content."

echo "=== [5] Extra: host bindings and non-root app process (teaching additions) ==="
api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
[[ -n "$api_cid" && -n "$db_cid" && -n "$gw_cid" ]] || fail "could not find this project's containers"
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY' || fail "port bindings are not limited to the gateway on 127.0.0.1"
import json, subprocess, sys
api_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    out = subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)
    return json.loads(out) or {}
if any(v for v in ports(api_cid).values()) or any(v for v in ports(db_cid).values()):
    sys.exit(1)
gw = ports(gw_cid)
b = gw.get("8080/tcp") or []
others = [k for k, v in gw.items() if v and k != "8080/tcp"]
sys.exit(0 if (len(b) == 1 and b[0].get("HostIp") == "127.0.0.1" and b[0].get("HostPort") == port and not others) else 1)
PY
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
[[ -n "$pid1_uid" && "$pid1_uid" != "0" ]] || fail "api PID 1 runs as root (uid=${pid1_uid})"
echo "PASS [5]: only the gateway is published on 127.0.0.1:${PORT}; api PID 1 uid=${pid1_uid}."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
