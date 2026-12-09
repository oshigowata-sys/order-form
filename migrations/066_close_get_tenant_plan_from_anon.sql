-- Migration 066: get_tenant_plan を未ログインから呼べない状態にする
--
-- 背景：
--   Supabase 診断 0028（anon から SECURITY DEFINER 関数が呼べる）の10本のうち、
--   閉じられるのはこの1本だけだった。残り9本（ログイン3・招待リンク6）は
--   未ログインの画面から呼ぶ必要があり、開いているのが仕様。
--   get_tenant_plan は「ログインした直後」に呼んでいるだけで、未ログインから呼ぶ必要はない。
--   （2026-10-22 の点検で保留にしていた1本。保留の理由＝呼び出し側が
--     未ログイン用のキーで呼んでいたため、先に閉じるとプラン判定が黙って
--     standard に落ちる＝画面には何も出ないまま機能差が狂う）
--
-- 先に済ませた前提（これが無いと壊れる）：
--   ・共通版 login.html をログイン済みの資格で呼ぶよう変更（PR #457・本番反映済）
--   ・父親版 login.html も同じ変更（hikaru PR #74・本番反映済）
--   両方とも本番で実機確認済み（jobs-test のテナントを一時的に premium にして、
--   プランが premium で入る＝standard に落ちていないことを確認）。
--
-- 2026-10-22 の学び：
--   anon だけ REVOKE しても効かない。CREATE FUNCTION 時に自動で付く
--   GRANT EXECUTE TO PUBLIC が残り、anon は PUBLIC に含まれるため通り続ける。
--   必ず FROM PUBLIC で剥がしてから、必要なロールにだけ付け直す。

REVOKE ALL ON FUNCTION public.get_tenant_plan(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_tenant_plan(uuid) FROM anon;

GRANT EXECUTE ON FUNCTION public.get_tenant_plan(uuid) TO authenticated, service_role;
