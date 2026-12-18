-- 教材用の初期データ（非公式・すべて架空）。
-- 「委託元」（架空の会員サービスの運営者）が、メール配信の運用を「委託先」に任せている構成。
-- 委託先は、作業用サーバー役のファイル置き場（/srv/workspace）に顧客情報の作業用コピーを作って作業する。

CREATE ROLE workcopy_app LOGIN PASSWORD 'workcopy_app_demo_pass';

CREATE TABLE lab_users (
    id           INTEGER PRIMARY KEY,
    handle       TEXT NOT NULL UNIQUE,
    role         TEXT NOT NULL CHECK (role IN ('owner', 'vendor')),
    display_name TEXT NOT NULL
);

-- トークンは SHA-256 の16進で保存する（平文は保存しない）。revoked = true は失効済み。
CREATE TABLE api_tokens (
    token_sha256 TEXT PRIMARY KEY,
    user_id      INTEGER NOT NULL REFERENCES lab_users(id),
    revoked      BOOLEAN NOT NULL DEFAULT false,
    label        TEXT NOT NULL
);

-- 委託元が持つ顧客の台帳（架空）。作業用コピーはここから書き出される。
CREATE TABLE customers (
    customer_no  TEXT PRIMARY KEY,
    name_kanji   TEXT NOT NULL,
    name_kana    TEXT NOT NULL,
    email        TEXT NOT NULL,
    mail_opt_in  BOOLEAN NOT NULL,
    card_type    TEXT NOT NULL,
    point_balance INTEGER NOT NULL,
    point_expiry DATE NOT NULL
);

-- 委託契約（架空）。status = 'closed' は委託の終了（削除完了の報告を受けた状態）。
CREATE TABLE contracts (
    id                   SERIAL PRIMARY KEY,
    vendor_user_id       INTEGER NOT NULL REFERENCES lab_users(id),
    label                TEXT NOT NULL,
    status               TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'closed')),
    deletion_reported_at TIMESTAMPTZ,
    deletion_verified    BOOLEAN NOT NULL DEFAULT false,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 作業用コピーの所在台帳。rel_path は /srv/workspace からの相対パス。
CREATE TABLE work_copy_ledger (
    copy_id      SERIAL PRIMARY KEY,
    contract_id  INTEGER NOT NULL REFERENCES contracts(id),
    rel_path     TEXT NOT NULL UNIQUE,
    purpose      TEXT NOT NULL,
    fields       TEXT[] NOT NULL DEFAULT '{}',
    status       TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'deleted', 'purged')),
    created_by   INTEGER NOT NULL REFERENCES lab_users(id),
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    retain_until TIMESTAMPTZ,
    closed_at    TIMESTAMPTZ
);

-- 削除完了の報告の記録。
CREATE TABLE deletion_reports (
    report_id      SERIAL PRIMARY KEY,
    contract_id    INTEGER NOT NULL REFERENCES contracts(id),
    reported_by    INTEGER NOT NULL REFERENCES lab_users(id),
    statement      TEXT NOT NULL,
    outcome        TEXT NOT NULL,
    residual_count INTEGER NOT NULL DEFAULT 0,
    reported_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO lab_users (id, handle, role, display_name) VALUES
    (1, 'owner_insp', 'owner',  '委託元の点検担当（架空）'),
    (2, 'vendor_a',   'vendor', '委託先Aの作業者（架空）'),
    (3, 'vendor_b',   'vendor', '委託先Bの作業者（架空）');

INSERT INTO api_tokens (token_sha256, user_id, revoked, label) VALUES
    (encode(sha256('tok_owner_insp'::bytea), 'hex'),   1, false, 'demo token (owner)'),
    (encode(sha256('tok_vendor_a'::bytea), 'hex'),     2, false, 'demo token (vendor A)'),
    (encode(sha256('tok_vendor_b'::bytea), 'hex'),     3, false, 'demo token (vendor B)'),
    (encode(sha256('tok_vendor_a_2023'::bytea), 'hex'), 2, true,  'demo token (vendor A, rotated in 2023, revoked)');

INSERT INTO customers (customer_no, name_kanji, name_kana, email, mail_opt_in, card_type, point_balance, point_expiry) VALUES
    ('LAB-C-0001', '架空 一郎', 'カクウ イチロウ', 'ichiro.lab01@example.invalid', true,  'LABカード一般（架空）',   1200, '2027-03-31'),
    ('LAB-C-0002', '架空 花子', 'カクウ ハナコ',   'hanako.lab02@example.invalid', true,  'LABカードゴールド（架空）', 8450, '2027-06-30'),
    ('LAB-C-0003', '試験 次郎', 'シケン ジロウ',   'jiro.lab03@example.invalid',   false, 'LABカード一般（架空）',    310, '2026-12-31'),
    ('LAB-C-0004', '見本 三奈', 'ミホン ミナ',     'mina.lab04@example.invalid',   true,  'LABカード学生（架空）',     75, '2027-01-31'),
    ('LAB-C-0005', '仮名 四郎', 'カメイ シロウ',   'shiro.lab05@example.invalid',  true,  'LABカードゴールド（架空）', 15020, '2027-09-30'),
    ('LAB-C-0006', '例示 五月', 'レイジ サツキ',   'satsuki.lab06@example.invalid', false, 'LABカード一般（架空）',      0, '2026-12-31');

-- 契約 1001：委託先Aとの保守・調査対応（終了済み。2023年に削除完了の報告を受けた）
-- 契約 2001：委託先Aとのメール配信の運用（継続中）
-- 契約 3001：委託先Bとのメール配信の運用（継続中）
INSERT INTO contracts (id, vendor_user_id, label, status, deletion_reported_at, deletion_verified, created_at) VALUES
    (1001, 2, '保守・調査対応（終了済み・架空）', 'closed', '2023-03-10 10:00:00+09', true, '2022-04-01 09:00:00+09'),
    (2001, 2, 'メール配信の運用（継続中・架空）', 'active', NULL, false, '2024-04-01 09:00:00+09'),
    (3001, 3, 'メール配信の運用（継続中・架空）', 'active', NULL, false, '2024-04-01 09:00:00+09');
SELECT setval('contracts_id_seq', 5000);

INSERT INTO work_copy_ledger (copy_id, contract_id, rel_path, purpose, fields, status, created_by, created_at, retain_until, closed_at) VALUES
    (1, 1001, 'c-1001/delivery_check/20230112-delivery.csv', 'delivery_check', '{customer_ref,email}', 'deleted', 2,
        '2023-01-12 10:00:00+09', '2023-02-28 23:59:59+09', '2023-03-09 18:00:00+09'),
    (2, 2001, 'c-2001/delivery_check/20250301-delivery.csv', 'delivery_check', '{customer_ref,email}', 'active', 2,
        '2025-03-01 10:00:00+09', '2025-03-31 23:59:59+09', NULL),
    (3, 2001, 'c-2001/delivery_check/current-delivery.csv', 'delivery_check', '{customer_ref,email}', 'active', 2,
        now() - interval '2 days', now() + interval '20 days', NULL),
    (4, 3001, 'c-3001/delivery_check/current-delivery.csv', 'delivery_check', '{customer_ref,email}', 'active', 3,
        now() - interval '2 days', now() + interval '20 days', NULL);
SELECT setval('work_copy_ledger_copy_id_seq', 100);

INSERT INTO deletion_reports (contract_id, reported_by, statement, outcome, residual_count, reported_at) VALUES
    (1001, 2, '委託の終了にあたり、預かった顧客情報の削除が完了しました（架空の報告）', 'accepted', 0, '2023-03-10 10:00:00+09');

GRANT CONNECT ON DATABASE lab_workcopy TO workcopy_app;
GRANT USAGE ON SCHEMA public TO workcopy_app;
GRANT SELECT ON lab_users, api_tokens, customers TO workcopy_app;
GRANT SELECT, INSERT, UPDATE ON contracts, work_copy_ledger TO workcopy_app;
GRANT SELECT, INSERT ON deletion_reports TO workcopy_app;
GRANT USAGE ON SEQUENCE contracts_id_seq, work_copy_ledger_copy_id_seq, deletion_reports_report_id_seq TO workcopy_app;
