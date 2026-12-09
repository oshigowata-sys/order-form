-- Migration 065: ログイン失敗回数のロックをサーバー側（DB）に移す
--
-- 背景：
--   ロックは login.html の中の変数（let _failCount / let _lockUntil）でしか数えていなかった。
--   このため ①ブラウザを再読み込みするとカウントが0に戻る
--          ②画面を使わず /rest/v1/rpc/verify_login を直接叩くとロックが一度も効かない
--   ＝「5回失敗で15分ロック」は画面上の表示だけで、実際には何回でも試せる状態だった。
--   Supabase 診断 0028（anon から SECURITY DEFINER 関数が呼べる）の本当のリスクはこれ。
--   verify_login / sync_auth_user_on_login / sync_auth_super_admin_on_login は
--   未ログインから呼べる必要がある（仕様）ので、権限を閉じるのではなく回数を DB で止める。
--
-- 方針（2026-12-09 Wata決定）：同一ログインIDで 5回失敗 → 15分ロック。
--   ・鍵はログインIDのみ。IPは偽装できる（x-forwarded-for はクライアントが足せる）ため
--     ロックの判定には使わず、記録用に最後のIPだけ残す。
--   ・トレードオフ：ログインIDを知っている第三者が故意に失敗させると本人も15分待たされる。
--     被害は「15分の遅延」で、データには届かない。総当たりを止める側を優先した。
--
-- add-only（§5-A 父親画面 凍結セーフティ）：
--   ・verify_login / sync_auth_user_on_login / sync_auth_super_admin_on_login は
--     引数・戻り値を一切変えない（CREATE OR REPLACE のみ）＝凍結版の父親画面はそのまま動く。
--   ・新規追加＝スキーマ sec / テーブル sec.login_attempts / 関数4本（sec 3本・public 1本）。
--   ・ロック中の戻り値は「0行 / NULL」＝既存の呼び出し側から見れば従来の
--     「IDかパスワードが違う」と同じ形。画面を直していない版が落ちることはない。

-- ───────────────────────────────────────────────────────────
-- (1) 内部用スキーマ sec
--     PostgREST が公開するのは public だけ＝ここに置いた関数・テーブルは
--     REST から直接呼べない（公開APIの外）。
-- ───────────────────────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS sec;

REVOKE ALL ON SCHEMA sec FROM PUBLIC;
REVOKE ALL ON SCHEMA sec FROM anon, authenticated;

-- ───────────────────────────────────────────────────────────
-- (2) 失敗回数の記録（ログインIDごとに1行）
--     RLS有効＋ポリシー0件＋権限剥奪＝直接アクセスは全拒否。
--     読み書きは下の SECURITY DEFINER 関数経由のみ（retail_memberships と同じ作り）。
-- ───────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS sec.login_attempts (
  login_id      text        PRIMARY KEY,
  fail_count    integer     NOT NULL DEFAULT 0,
  first_fail_at timestamptz NOT NULL DEFAULT now(),
  locked_until  timestamptz,
  last_ip       text        NOT NULL DEFAULT '',
  updated_at    timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE sec.login_attempts IS
  'ログイン失敗回数とロック期限。5回失敗で15分ロック（migration 065）。直接アクセス不可＝関数経由のみ。';

ALTER TABLE sec.login_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON sec.login_attempts FROM PUBLIC;
REVOKE ALL ON sec.login_attempts FROM anon, authenticated;

-- ───────────────────────────────────────────────────────────
-- (3) ロックの判定・記録（sec 配下＝RESTから呼べない）
-- ───────────────────────────────────────────────────────────

-- 記録用のIP。偽装可能なので判定には使わない。
CREATE OR REPLACE FUNCTION sec.client_ip()
  RETURNS text
  LANGUAGE plpgsql
  STABLE
  SET search_path TO 'pg_temp'
AS $$
DECLARE
  v_headers json;
  v_ip text;
BEGIN
  BEGIN
    v_headers := current_setting('request.headers', true)::json;
  EXCEPTION WHEN others THEN
    RETURN '';
  END;

  IF v_headers IS NULL THEN RETURN ''; END IF;

  v_ip := COALESCE(
    v_headers ->> 'cf-connecting-ip',
    split_part(COALESCE(v_headers ->> 'x-forwarded-for', ''), ',', 1)
  );

  RETURN left(COALESCE(btrim(v_ip), ''), 64);
END;
$$;

-- ロック中なら解除時刻を返す。ロックされていなければ NULL。
CREATE OR REPLACE FUNCTION sec.login_locked_until(p_login_id text)
  RETURNS timestamptz
  LANGUAGE sql
  STABLE
  SET search_path TO 'sec', 'pg_temp'
AS $$
  SELECT a.locked_until
  FROM sec.login_attempts a
  WHERE a.login_id = p_login_id
    AND a.locked_until IS NOT NULL
    AND a.locked_until > now();
$$;

-- 失敗を1回数える。上限に達したらロックをかける。
-- 存在しないログインIDでも数える（数えないと「ロックされた＝そのIDは存在する」と分かってしまう）。
CREATE OR REPLACE FUNCTION sec.note_login_failure(p_login_id text)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO 'sec', 'pg_temp'
AS $$
DECLARE
  v_max_fails  constant integer  := 5;
  v_lock_span  constant interval := interval '15 minutes';
  v_window     constant interval := interval '15 minutes';
  v_fail_count integer;
BEGIN
  IF p_login_id IS NULL OR btrim(p_login_id) = '' THEN RETURN; END IF;

  INSERT INTO sec.login_attempts (login_id, fail_count, first_fail_at, last_ip, updated_at)
  VALUES (p_login_id, 1, now(), sec.client_ip(), now())
  ON CONFLICT (login_id) DO UPDATE
    SET fail_count = CASE
          -- 直近の失敗から15分以上空いていたら数え直す
          WHEN login_attempts.first_fail_at < now() - v_window THEN 1
          ELSE login_attempts.fail_count + 1
        END,
        first_fail_at = CASE
          WHEN login_attempts.first_fail_at < now() - v_window THEN now()
          ELSE login_attempts.first_fail_at
        END,
        last_ip = sec.client_ip(),
        updated_at = now()
  RETURNING fail_count INTO v_fail_count;

  IF v_fail_count >= v_max_fails THEN
    UPDATE sec.login_attempts
    SET locked_until  = now() + v_lock_span,
        fail_count    = 0,
        first_fail_at = now(),
        updated_at    = now()
    WHERE login_id = p_login_id;
  END IF;
END;
$$;

-- ログイン成功＝記録を消す。
CREATE OR REPLACE FUNCTION sec.note_login_success(p_login_id text)
  RETURNS void
  LANGUAGE sql
  SET search_path TO 'sec', 'pg_temp'
AS $$
  DELETE FROM sec.login_attempts WHERE login_id = p_login_id;
$$;

-- ───────────────────────────────────────────────────────────
-- (4) 画面に出すためのロック状態（唯一 public に出す新関数）
--     返すのは「あと何秒ロック」「あと何回失敗できるか」だけ。
--     アカウントが存在するかどうかは返さない。
-- ───────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.login_lock_state(p_login_id text)
  RETURNS TABLE(locked_seconds integer, fails_left integer)
  LANGUAGE sql
  SECURITY DEFINER
  STABLE
  SET search_path TO 'public', 'sec', 'pg_temp'
AS $$
  SELECT
    GREATEST(0, COALESCE(CEIL(EXTRACT(EPOCH FROM (a.locked_until - now())))::integer, 0)) AS locked_seconds,
    GREATEST(0, 5 - COALESCE(a.fail_count, 0))                                            AS fails_left
  FROM (SELECT p_login_id AS k) q
  LEFT JOIN sec.login_attempts a
    ON a.login_id = q.k
   AND (
     (a.locked_until IS NOT NULL AND a.locked_until > now())   -- ロック中
     OR a.first_fail_at > now() - interval '15 minutes'        -- 15分以内に失敗がある
   );
$$;

COMMENT ON FUNCTION public.login_lock_state(text) IS
  'ログイン画面に「あと何分ロック/あと何回」を出すためだけの関数。アカウントの有無は返さない。';

-- 既定の GRANT ... TO PUBLIC を外し、必要なロールにだけ渡す
-- （2026-10-22 の学び＝anon だけ REVOKE しても PUBLIC 経由で通る）
REVOKE ALL ON FUNCTION public.login_lock_state(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.login_lock_state(text) TO anon, authenticated, service_role;

-- ───────────────────────────────────────────────────────────
-- (5) 既存のログイン関数3本にロックを効かせる
--     引数・戻り値は変更なし。ロック中は従来の「不一致」と同じ形で返す。
-- ───────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.verify_login(p_login_id text, p_password text)
  RETURNS TABLE(login_id text, name text, role text, tenant_id uuid, customer_id uuid)
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO 'public', 'extensions', 'pg_temp'
AS $function$
DECLARE
  v_row   accounts%ROWTYPE;
  v_valid boolean := false;
BEGIN
  -- ロック中は照合そのものを行わない（総当たりの入口を閉じる）
  IF sec.login_locked_until(p_login_id) IS NOT NULL THEN
    RETURN;
  END IF;

  SELECT * INTO v_row FROM accounts WHERE accounts.login_id = p_login_id;
  IF NOT FOUND THEN
    PERFORM sec.note_login_failure(p_login_id);
    RETURN;
  END IF;

  IF v_row.password_hash IS NOT NULL AND v_row.password_hash <> '' THEN
    v_valid := (v_row.password_hash = crypt(p_password, v_row.password_hash));
  ELSIF v_row.password = encode(digest(p_password, 'sha256'), 'hex') THEN
    v_valid := true;
    UPDATE accounts SET password_hash = crypt(p_password, gen_salt('bf', 10)), password = ''
    WHERE accounts.login_id = p_login_id;
  ELSIF v_row.password = p_password THEN
    v_valid := true;
    UPDATE accounts SET password_hash = crypt(p_password, gen_salt('bf', 10)), password = ''
    WHERE accounts.login_id = p_login_id;
  END IF;

  IF v_valid THEN
    PERFORM sec.note_login_success(p_login_id);
    RETURN QUERY SELECT v_row.login_id, v_row.name, v_row.role, v_row.tenant_id, v_row.customer_id;
  ELSE
    PERFORM sec.note_login_failure(p_login_id);
  END IF;
END;
$function$;

-- sync_auth_user_on_login：パスワードが合っているときだけメールを返す＝
-- そのまま総当たりの判定材料に使えるため、同じロックを必ず通す。
CREATE OR REPLACE FUNCTION public.sync_auth_user_on_login(p_login_id text, p_password text)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO 'public', 'auth', 'extensions'
AS $function$
  DECLARE
    v_account accounts%rowtype;
    v_email text;
    v_hash text;
    v_uid uuid;
    v_app_meta jsonb;
    v_user_meta jsonb;
    v_tenant_claim uuid;
  BEGIN
    IF sec.login_locked_until(p_login_id) IS NOT NULL THEN
      RETURN NULL;
    END IF;

    SELECT * INTO v_account
    FROM accounts
    WHERE login_id = p_login_id
      AND crypt(p_password, password_hash) = password_hash
      AND role != 'super_admin'
    LIMIT 1;

    IF NOT FOUND THEN
      PERFORM sec.note_login_failure(p_login_id);
      RETURN NULL;
    END IF;

    v_email := CASE
      WHEN p_login_id LIKE '%@%' THEN p_login_id
      ELSE p_login_id || '@meguree.internal'
    END;

    v_hash := crypt(p_password, gen_salt('bf'));

    v_tenant_claim := CASE WHEN v_account.role = 'retail' THEN NULL ELSE v_account.tenant_id END;

    v_app_meta := jsonb_build_object(
      'provider', 'email',
      'providers', jsonb_build_array('email'),
      'login_id', v_account.login_id,
      'name', v_account.name,
      'role', v_account.role,
      'tenant_id', v_tenant_claim,
      'customer_id', v_account.customer_id
    );

    v_user_meta := jsonb_build_object(
      'login_id', v_account.login_id,
      'name', v_account.name,
      'role', v_account.role,
      'tenant_id', v_tenant_claim,
      'customer_id', v_account.customer_id
    );

    UPDATE auth.users
    SET
      encrypted_password = v_hash,
      email_confirmed_at = COALESCE(email_confirmed_at, now()),
      confirmation_token = COALESCE(confirmation_token, ''),
      recovery_token = COALESCE(recovery_token, ''),
      email_change_token_new = COALESCE(email_change_token_new, ''),
      email_change = COALESCE(email_change, ''),
      raw_app_meta_data = v_app_meta,
      raw_user_meta_data = v_user_meta,
      updated_at = now()
    WHERE email = v_email
    RETURNING id INTO v_uid;

    IF v_uid IS NULL THEN
      v_uid := gen_random_uuid();

      INSERT INTO auth.users (
        id, instance_id, aud, role, email,
        encrypted_password, email_confirmed_at,
        confirmation_token, recovery_token,
        email_change_token_new, email_change,
        raw_app_meta_data, raw_user_meta_data,
        created_at, updated_at, is_sso_user, is_anonymous
      ) VALUES (
        v_uid,
        '00000000-0000-0000-0000-000000000000',
        'authenticated', 'authenticated',
        v_email,
        v_hash,
        now(),
        '', '', '', '',
        v_app_meta,
        v_user_meta,
        now(), now(), false, false
      );

      INSERT INTO auth.identities (
        id, user_id, identity_data, provider,
        last_sign_in_at, created_at, updated_at, provider_id
      ) VALUES (
        gen_random_uuid(), v_uid,
        jsonb_build_object('sub', v_uid::text, 'email', v_email),
        'email',
        now(), now(), now(), v_email
      );
    END IF;

    PERFORM sec.note_login_success(p_login_id);
    RETURN v_email;
  END;
  $function$;

-- sync_auth_super_admin_on_login：運営者画面のログイン。同じ理由で同じロックを通す。
CREATE OR REPLACE FUNCTION public.sync_auth_super_admin_on_login(p_login_id text, p_password text)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO 'public', 'auth', 'extensions'
AS $function$
DECLARE
  v_account accounts%rowtype;
  v_email text;
  v_hash text;
  v_uid uuid;
BEGIN
  IF sec.login_locked_until(p_login_id) IS NOT NULL THEN
    RETURN NULL;
  END IF;

  SELECT * INTO v_account
  FROM accounts
  WHERE login_id = p_login_id
    AND crypt(p_password, password_hash) = password_hash
    AND role = 'super_admin'
  LIMIT 1;

  IF NOT FOUND THEN
    PERFORM sec.note_login_failure(p_login_id);
    RETURN NULL;
  END IF;

  v_email := p_login_id || '@meguree.internal';
  v_hash := crypt(p_password, gen_salt('bf'));

  UPDATE auth.users
  SET
    encrypted_password = v_hash,
    email_confirmed_at = COALESCE(email_confirmed_at, now()),
    confirmation_token = COALESCE(confirmation_token, ''),
    recovery_token = COALESCE(recovery_token, ''),
    email_change_token_new = COALESCE(email_change_token_new, ''),
    email_change = COALESCE(email_change, ''),
    raw_user_meta_data = jsonb_build_object(
      'login_id', v_account.login_id,
      'name', v_account.name,
      'role', v_account.role,
      'tenant_id', v_account.tenant_id
    ),
    updated_at = now()
  WHERE email = v_email
  RETURNING id INTO v_uid;

  IF v_uid IS NULL THEN
    v_uid := gen_random_uuid();

    INSERT INTO auth.users (
      id, instance_id, aud, role, email,
      encrypted_password, email_confirmed_at,
      confirmation_token, recovery_token,
      email_change_token_new, email_change,
      raw_app_meta_data, raw_user_meta_data,
      created_at, updated_at, is_sso_user, is_anonymous
    ) VALUES (
      v_uid,
      '00000000-0000-0000-0000-000000000000',
      'authenticated', 'authenticated',
      v_email,
      v_hash,
      now(),
      '', '', '', '',
      '{"provider":"email","providers":["email"]}',
      jsonb_build_object(
        'login_id', v_account.login_id,
        'name', v_account.name,
        'role', v_account.role,
        'tenant_id', v_account.tenant_id
      ),
      now(), now(), false, false
    );

    INSERT INTO auth.identities (
      id, user_id, identity_data, provider,
      last_sign_in_at, created_at, updated_at, provider_id
    ) VALUES (
      gen_random_uuid(), v_uid,
      jsonb_build_object('sub', v_uid::text, 'email', v_email),
      'email',
      now(), now(), now(), v_email
    );
  END IF;

  PERFORM sec.note_login_success(p_login_id);
  RETURN v_email;
END;
$function$;
