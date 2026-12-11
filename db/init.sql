-- 教材用の架空データだけを入れる（実在の人物・学校・団体とは関係ありません）
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_app;

CREATE TABLE lab_forms (
    form_id            serial PRIMARY KEY,
    form_code          text UNIQUE NOT NULL,
    title              text NOT NULL,
    collects_personal  boolean NOT NULL DEFAULT true,
    is_open            boolean NOT NULL DEFAULT true,
    -- 回答後の「入力内容を確認する」ボタンが表示する範囲
    --   own = 回答者本人の回答だけ / all = そのフォームの全回答
    confirmation_scope text NOT NULL DEFAULT 'own' CHECK (confirmation_scope IN ('own', 'all')),
    closing_message    text NOT NULL DEFAULT '',
    updated_at         timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE lab_operators (
    operator_id  serial PRIMARY KEY,
    display_name text NOT NULL,
    login_key    text UNIQUE NOT NULL
);

CREATE TABLE lab_responses (
    response_id    serial PRIMARY KEY,
    form_id        integer NOT NULL REFERENCES lab_forms(form_id),
    receipt_code   text UNIQUE NOT NULL,
    applicant_name text NOT NULL,
    name_kana      text NOT NULL,
    school_name    text NOT NULL,
    email          text NOT NULL,
    phone          text NOT NULL,
    question       text NOT NULL DEFAULT '',
    submitted_at   timestamptz NOT NULL DEFAULT now()
);

-- 閲覧の記録（誰の回答が誰に表示されたか）。個人情報・受付番号は入れない
CREATE TABLE lab_view_events (
    event_id           bigserial PRIMARY KEY,
    form_code          text NOT NULL,
    endpoint_kind      text NOT NULL,
    viewer_kind        text NOT NULL,
    viewer_response_id integer,
    viewer_operator_id integer,
    shown_response_ids integer[] NOT NULL DEFAULT '{}',
    shown_count        integer NOT NULL DEFAULT 0,
    decision           text NOT NULL,
    created_at         timestamptz NOT NULL DEFAULT now()
);

-- 設定変更の履歴（誰が・どの項目を・何から何へ・受け付けたか）
CREATE TABLE lab_setting_changes (
    change_id   bigserial PRIMARY KEY,
    form_code   text NOT NULL,
    operator_id integer,
    field       text NOT NULL,
    old_value   text,
    new_value   text,
    decision    text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- アプリの接続ロールに渡す権限（main と solution で同じ）
GRANT SELECT ON lab_forms, lab_operators TO lab_app;
GRANT UPDATE (confirmation_scope, closing_message, updated_at) ON lab_forms TO lab_app;
GRANT SELECT, INSERT ON lab_responses TO lab_app;
GRANT INSERT ON lab_view_events, lab_setting_changes TO lab_app;
GRANT USAGE ON SEQUENCE lab_responses_response_id_seq,
                        lab_view_events_event_id_seq,
                        lab_setting_changes_change_id_seq TO lab_app;

INSERT INTO lab_forms (form_code, title, collects_personal, is_open, confirmation_scope, closing_message)
VALUES ('open-day-2026', '中学生 体験入学 参加申込フォーム（架空のデモ）', true, true,
        -- 層1（設定層）：回答者に見せる範囲は本人の回答だけにして公開する
        'own',
        'お申し込みを受け付けました。入力内容は下のボタンで確認できます。');

INSERT INTO lab_operators (display_name, login_key) VALUES
    ('運用担当A（架空）', 'tok_demo_operator_a'),
    ('運用担当B（架空）', 'tok_demo_operator_b');

INSERT INTO lab_responses (form_id, receipt_code, applicant_name, name_kana, school_name, email, phone, question)
SELECT f.form_id, gen_random_uuid()::text, v.applicant_name, v.name_kana, v.school_name, v.email, v.phone, v.question
FROM lab_forms f
CROSS JOIN (VALUES
    ('山田 太郎', 'やまだ たろう', '東京都サンプル区立第一中学校', 'taro.yamada@example.invalid', '090-0000-0011', '部活動の見学はできますか。'),
    ('佐藤 花子', 'さとう はなこ', '東京都サンプル区立第二中学校', 'hanako.sato@example.invalid', '090-0000-0012', '通学に1時間ほどかかります。相談できますか。'),
    ('鈴木 一郎', 'すずき いちろう', '東京都サンプル区立第一中学校', 'ichiro.suzuki@example.invalid', '090-0000-0013', '持病があり当日の配慮について相談したいです。'),
    ('高橋 美咲', 'たかはし みさき', '東京都サンプル区立第三中学校', 'misaki.takahashi@example.invalid', '090-0000-0014', '保護者も同伴できますか。'),
    ('田中 健太', 'たなか けんた', '東京都サンプル区立第二中学校', 'kenta.tanaka@example.invalid', '090-0000-0015', '奨学金の説明はありますか。')
) AS v(applicant_name, name_kana, school_name, email, phone, question)
WHERE f.form_code = 'open-day-2026';
