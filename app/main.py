"""教材用の小さなチーム共有ポータル（架空データ・修正済み）。実在のサービスの実装を写したものではありません。"""
import hashlib
import logging
import os
import threading
import time
from contextlib import asynccontextmanager
from typing import Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-team-share-lab"
VALID_VISIBILITY = ("public", "private")
PROBE_LOGIN = "lab_probe_student"

logger = logging.getLogger("lab_portal")


def _scan_interval_seconds() -> int:
    try:
        return max(5, int(os.environ.get("LAB_SCAN_INTERVAL_SECONDS", "60")))
    except ValueError:
        return 60


def _scheduled_scan_loop() -> None:
    # 層4：起動直後に1回、その後は一定間隔で学生権限プローブの点検を自動実行する
    interval = _scan_interval_seconds()
    while True:
        try:
            with get_conn() as conn:
                run_visibility_scan(conn, "scheduled")
            time.sleep(interval)
        except Exception as exc:  # DB の起動待ちなど。詳細（本文など）はログに出さない
            logger.warning("scheduled visibility scan failed: %s", type(exc).__name__)
            time.sleep(3)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    threading.Thread(target=_scheduled_scan_loop, name="visibility-scan", daemon=True).start()
    yield


app = FastAPI(title="Demo Team Share Portal", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


@app.exception_handler(psycopg.Error)
async def handle_db_error(_request: Request, exc: psycopg.Error):
    logger.error("database error: sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
    return JSONResponse(status_code=500, content={"detail": "internal_server_error"})


class TeamCreate(BaseModel):
    team_name: str
    visibility: Optional[str] = None
    description: Optional[str] = ""


class TeamPatch(BaseModel):
    visibility: Optional[str] = None
    description: Optional[str] = None


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def authenticate(conn, authorization: Optional[str]) -> Optional[dict]:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization[len("Bearer "):].strip()
    if not token or len(token) > 128:
        return None
    token_hash = hashlib.sha256(token.encode("utf-8")).hexdigest()
    with conn.cursor() as cur:
        cur.execute(
            "SELECT account_id, login, display_name, role FROM lab_accounts WHERE token_sha256 = %s",
            (token_hash,),
        )
        return cur.fetchone()


def require_account(conn, authorization: Optional[str]) -> dict:
    acct = authenticate(conn, authorization)
    if not acct:
        raise HTTPException(status_code=401, detail="authentication_required")
    return acct


def load_team(conn, team_id: int) -> Optional[dict]:
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT team_id, team_code, team_name, description, visibility, public_approved, owner_account_id
            FROM lab_teams WHERE team_id = %s
            """,
            (team_id,),
        )
        return cur.fetchone()


def all_teams(conn) -> list[dict]:
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT team_id, team_code, team_name, description, visibility, public_approved, owner_account_id
            FROM lab_teams ORDER BY team_id
            """
        )
        return cur.fetchall()


def member_role(conn, team_id: int, account_id: int) -> Optional[str]:
    with conn.cursor() as cur:
        cur.execute(
            "SELECT member_role FROM lab_team_members WHERE team_id = %s AND account_id = %s",
            (team_id, account_id),
        )
        row = cur.fetchone()
    return row["member_role"] if row else None


def can_view_team(conn, acct: dict, team: dict) -> bool:
    if team["visibility"] == "public":
        return True
    return member_role(conn, team["team_id"], acct["account_id"]) is not None


def can_view_file(conn, acct: dict, team: dict, label: str) -> bool:
    # 層3：restricted（個人情報を含む）ファイルは、チームが public でもメンバーにしか見せない
    if not can_view_team(conn, acct, team):
        return False
    if label == "internal":
        return True
    return member_role(conn, team["team_id"], acct["account_id"]) is not None


def visible_files(conn, acct: dict, team: dict) -> list[dict]:
    with conn.cursor() as cur:
        cur.execute(
            "SELECT file_id, file_name, label FROM lab_files WHERE team_id = %s ORDER BY file_id",
            (team["team_id"],),
        )
        rows = cur.fetchall()
    return [r for r in rows if can_view_file(conn, acct, team, r["label"])]


def normalize_visibility(raw: str) -> str:
    value = raw.strip().lower()
    if value not in VALID_VISIBILITY:
        raise HTTPException(status_code=422, detail="invalid_visibility")
    return value


def owner_can_set_public(conn) -> bool:
    with conn.cursor() as cur:
        cur.execute("SELECT setting_value FROM lab_tenant_settings WHERE setting_key = 'owner_can_set_public'")
        row = cur.fetchone()
    return bool(row) and row["setting_value"] == "true"


def ensure_visibility_allowed(conn, acct: dict, visibility: str) -> None:
    # 層2：正規化した後の値で判定する。public にできるのは管理者だけ（組織設定で所有者に許すときを除く）
    if visibility == "public" and acct["role"] != "admin" and not owner_can_set_public(conn):
        raise HTTPException(status_code=403, detail="visibility_public_not_allowed")


def team_out(team: dict, is_member: bool) -> dict:
    return {
        "team_id": team["team_id"],
        "team_code": team["team_code"],
        "team_name": team["team_name"],
        "description": team["description"],
        "visibility": team["visibility"],
        "is_member": is_member,
    }


def run_visibility_scan(conn, trigger_kind: str) -> dict:
    """層4：メンバーのいない学生権限のプローブアカウントから見えるものを、本番と同じ判定関数で点検する。"""
    with conn.cursor() as cur:
        cur.execute(
            "SELECT account_id, login, display_name, role FROM lab_accounts WHERE login = %s AND role = 'student'",
            (PROBE_LOGIN,),
        )
        probe = cur.fetchone()
    if not probe:
        raise RuntimeError("probe account missing")
    findings = []
    for team in all_teams(conn):
        if not can_view_team(conn, probe, team):
            continue
        probe_is_member = member_role(conn, team["team_id"], probe["account_id"]) is not None
        if not probe_is_member and not team["public_approved"]:
            findings.append({
                "team_id": team["team_id"],
                "team_code": team["team_code"],
                "reason": "unapproved_team_visible_to_student_probe",
            })
        for f in visible_files(conn, probe, team):
            if f["label"] == "restricted":
                findings.append({
                    "team_id": team["team_id"],
                    "team_code": team["team_code"],
                    "file_id": f["file_id"],
                    "reason": "restricted_file_visible_to_student_probe",
                })
    with conn.cursor() as cur:
        cur.execute(
            """
            INSERT INTO lab_visibility_scans (trigger_kind, finding_count, findings)
            VALUES (%s, %s, %s) RETURNING scan_id, run_at
            """,
            (trigger_kind, len(findings), Jsonb(findings)),
        )
        row = cur.fetchone()
    conn.commit()
    return {
        "scan_id": row["scan_id"],
        "run_at": row["run_at"].isoformat(),
        "trigger": trigger_kind,
        "probe_login": PROBE_LOGIN,
        "finding_count": len(findings),
        "findings": findings,
    }


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM lab_teams WHERE team_id < 1000")
        cnt = cur.fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": "hardened-solution", "teams_seeded": cnt}


@app.get("/api/teams")
def list_teams(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        acct = require_account(conn, authorization)
        out = []
        for team in all_teams(conn):
            if can_view_team(conn, acct, team):
                out.append(team_out(team, member_role(conn, team["team_id"], acct["account_id"]) is not None))
    return {"teams": out}


@app.get("/api/teams/{team_id}/files")
def list_team_files(team_id: int, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        acct = require_account(conn, authorization)
        team = load_team(conn, team_id)
        if not team or not can_view_team(conn, acct, team):
            raise HTTPException(status_code=404, detail="not_found")
        files = visible_files(conn, acct, team)
    return {"team_id": team_id, "files": files}


@app.get("/api/teams/{team_id}/files/{file_id}")
def get_team_file(team_id: int, file_id: int, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        acct = require_account(conn, authorization)
        team = load_team(conn, team_id)
        if not team or not can_view_team(conn, acct, team):
            raise HTTPException(status_code=404, detail="not_found")
        with conn.cursor() as cur:
            cur.execute(
                "SELECT file_id, team_id, file_name, label, content_text FROM lab_files WHERE team_id = %s AND file_id = %s",
                (team_id, file_id),
            )
            row = cur.fetchone()
        # 存在しないファイルと見せられないファイルを同じ 404 にする（区分の有無を推測させない）
        if not row or not can_view_file(conn, acct, team, row["label"]):
            raise HTTPException(status_code=404, detail="not_found")
    return row


@app.post("/api/teams", status_code=201)
def create_team(body: TeamCreate, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        acct = require_account(conn, authorization)
        if acct["role"] not in ("admin", "staff"):
            raise HTTPException(status_code=403, detail="staff_or_admin_required")
        name = body.team_name.strip()
        if not name or len(name) > 80:
            raise HTTPException(status_code=422, detail="invalid_team_name")
        visibility = normalize_visibility(body.visibility or "private")
        ensure_visibility_allowed(conn, acct, visibility)
        description = (body.description or "")[:200]
        with conn.cursor() as cur:
            cur.execute("SELECT nextval(pg_get_serial_sequence('lab_teams', 'team_id')) AS id")
            new_id = cur.fetchone()["id"]
            cur.execute(
                """
                INSERT INTO lab_teams (team_id, team_code, team_name, description, visibility, owner_account_id)
                VALUES (%s, %s, %s, %s, %s, %s)
                """,
                (new_id, f"LAB-T{new_id}", name, description, visibility, acct["account_id"]),
            )
            cur.execute(
                "INSERT INTO lab_team_members (team_id, account_id, member_role) VALUES (%s, %s, 'owner')",
                (new_id, acct["account_id"]),
            )
        conn.commit()
        team = load_team(conn, new_id)
    return team_out(team, True)


@app.patch("/api/teams/{team_id}")
def update_team(team_id: int, body: TeamPatch, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        acct = require_account(conn, authorization)
        team = load_team(conn, team_id)
        # 管理者は所属していない private のチームも管理できる（中身の閲覧権限は与えない）
        if not team or (acct["role"] != "admin" and not can_view_team(conn, acct, team)):
            raise HTTPException(status_code=404, detail="not_found")
        role = member_role(conn, team_id, acct["account_id"])
        if acct["role"] != "admin" and role != "owner":
            raise HTTPException(status_code=403, detail="owner_or_admin_required")
        with conn.cursor() as cur:
            if body.visibility is not None:
                visibility = normalize_visibility(body.visibility)
                ensure_visibility_allowed(conn, acct, visibility)
                cur.execute("UPDATE lab_teams SET visibility = %s WHERE team_id = %s", (visibility, team_id))
            if body.description is not None:
                cur.execute("UPDATE lab_teams SET description = %s WHERE team_id = %s", (body.description[:200], team_id))
        conn.commit()
        team = load_team(conn, team_id)
    return team_out(team, role is not None)


@app.post("/api/admin/visibility-scan")
def visibility_scan(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        acct = require_account(conn, authorization)
        if acct["role"] != "admin":
            raise HTTPException(status_code=403, detail="admin_required")
        return run_visibility_scan(conn, "manual")
