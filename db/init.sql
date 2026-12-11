-- 教材用の架空データ。実在の組織・人物・テナントとは関係ありません。

CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';
GRANT CONNECT ON DATABASE lab_portal TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;
-- この後に作るテーブル・シーケンスへアプリ接続ロールの読み書き権限を付ける
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE ON TABLES TO lab_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO lab_app;

CREATE TABLE lab_accounts (
    account_id INTEGER PRIMARY KEY,
    login TEXT UNIQUE NOT NULL,
    display_name TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role IN ('admin', 'staff', 'student')),
    token_sha256 TEXT UNIQUE NOT NULL
);

INSERT INTO lab_accounts (account_id, login, display_name, role, token_sha256) VALUES
    (1, 'lab_admin', '管理者 デモ', 'admin', encode(sha256(convert_to('tok_admin_demo', 'UTF8')), 'hex')),
    (2, 'lab_staff_yamada', '山田 太郎', 'staff', encode(sha256(convert_to('tok_staff_yamada', 'UTF8')), 'hex')),
    (3, 'lab_staff_suzuki', '鈴木 一郎', 'staff', encode(sha256(convert_to('tok_staff_suzuki', 'UTF8')), 'hex')),
    (4, 'lab_staff_takahashi', '高橋 次郎', 'staff', encode(sha256(convert_to('tok_staff_takahashi', 'UTF8')), 'hex')),
    (5, 'lab_student_ito', '伊藤 美咲', 'student', encode(sha256(convert_to('tok_student_ito', 'UTF8')), 'hex')),
    (6, 'lab_student_watanabe', '渡辺 健太', 'student', encode(sha256(convert_to('tok_student_watanabe', 'UTF8')), 'hex')),
    (7, 'lab_probe_student', '監視用プローブ（学生権限）', 'student', encode(sha256(convert_to('tok_probe_student', 'UTF8')), 'hex'));

-- visibility：public＝同じ組織の認証済みアカウントなら誰でもチームとファイルを閲覧できる／private＝チームのメンバーだけ
-- public_approved：管理者が「全学向けに公開してよい」と承認したチームか（教材用の項目）
CREATE TABLE lab_teams (
    team_id SERIAL PRIMARY KEY,
    team_code TEXT UNIQUE NOT NULL,
    team_name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    visibility TEXT NOT NULL CHECK (visibility IN ('public', 'private')),
    public_approved BOOLEAN NOT NULL DEFAULT FALSE,
    owner_account_id INTEGER NOT NULL REFERENCES lab_accounts(account_id)
);

-- 層1：教職員だけで使うチーム LAB-T101 はメンバー限定（private）にする
INSERT INTO lab_teams (team_id, team_code, team_name, description, visibility, public_approved, owner_account_id) VALUES
    (101, 'LAB-T101', '教務担当（教職員のみ）', '成績確定作業と非常勤講師の書類を扱う教職員チーム', 'private', FALSE, 2),
    (102, 'LAB-T102', '全学お知らせ', '全学生・教職員向けのお知らせ', 'public', TRUE, 1),
    (103, 'LAB-T103', 'サンプル演習クラス', '授業用のクラスチーム', 'private', FALSE, 4);
SELECT setval('lab_teams_team_id_seq', 1000);

CREATE TABLE lab_team_members (
    team_id INTEGER NOT NULL REFERENCES lab_teams(team_id),
    account_id INTEGER NOT NULL REFERENCES lab_accounts(account_id),
    member_role TEXT NOT NULL CHECK (member_role IN ('owner', 'member')),
    PRIMARY KEY (team_id, account_id)
);

INSERT INTO lab_team_members (team_id, account_id, member_role) VALUES
    (101, 2, 'owner'),
    (101, 3, 'member'),
    (102, 1, 'owner'),
    (102, 4, 'member'),
    (103, 4, 'owner'),
    (103, 5, 'member');

-- label：internal＝チームを閲覧できる人向け／restricted＝個人情報を含み、チームのメンバーだけに限る
CREATE TABLE lab_files (
    file_id INTEGER PRIMARY KEY,
    team_id INTEGER NOT NULL REFERENCES lab_teams(team_id),
    file_name TEXT NOT NULL,
    label TEXT NOT NULL CHECK (label IN ('internal', 'restricted')),
    content_text TEXT NOT NULL
);

INSERT INTO lab_files (file_id, team_id, file_name, label, content_text) VALUES
    (1001, 101, 'grades_dummy.csv', 'restricted',
     E'学籍番号,氏名,科目,評価\nS0001,佐藤 花子,サンプル演習Ⅰ,A\nS0002,中村 彩,サンプル演習Ⅰ,B\n連絡先(架空): 090-0000-0011'),
    (1002, 101, 'lecturer_cv_dummy.txt', 'restricted',
     '【架空履歴書】氏名: 小林 誠 / 住所: 東京都サンプル区1-2-3 / 電話: 090-0000-0012 / mail: makoto.kobayashi@example.invalid'),
    (1003, 101, 'staff_meeting_notes.txt', 'internal',
     '【架空】教務担当の打合せメモ：成績確定作業は第3週に実施する'),
    (2001, 102, 'campus_notice.txt', 'internal',
     '【架空】全学お知らせ：サンプル区キャンパスの停電点検は土曜日です'),
    (2002, 102, 'credit_transfer_list_dummy.txt', 'restricted',
     '【架空】単位互換の受講者一覧：加藤 優（サンプル大学）単位取得 / 連絡先 090-0000-0013'),
    (3001, 103, 'assignment_01.txt', 'internal',
     '【架空】演習課題1：サンプルデータを集計する');

-- 組織（テナント）全体の管理設定
CREATE TABLE lab_tenant_settings (
    setting_key TEXT PRIMARY KEY,
    setting_value TEXT NOT NULL
);

-- 層2：所有者は公開範囲に public を選べない（public にできるのは管理者だけ）
INSERT INTO lab_tenant_settings (setting_key, setting_value) VALUES
    ('owner_can_set_public', 'false');

-- 層4：学生権限のプローブアカウントで行った点検の記録（ファイル本文は入れない）
CREATE TABLE lab_visibility_scans (
    scan_id SERIAL PRIMARY KEY,
    run_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    trigger_kind TEXT NOT NULL CHECK (trigger_kind IN ('scheduled', 'manual')),
    finding_count INTEGER NOT NULL CHECK (finding_count >= 0),
    findings JSONB NOT NULL
);
