-- =============================================================================
-- 00-roles-schemas.sql —— 首次起栈后，以超级用户 supabase_admin 执行
-- -----------------------------------------------------------------------------
-- 注意：supautils 限制「保留角色」(authenticator 等) 仅超级用户可改，而镜像里的
-- postgres 角色并非超级用户，故本脚本须以 supabase_admin 执行，例如：
--   docker exec -i order-app-db psql -U supabase_admin -d postgres \
--     -v ON_ERROR_STOP=1 -v pgpass="$POSTGRES_PASSWORD" -f - < 本文件
--
-- supabase/postgres:17 镜像已自动创建全部角色（authenticator / supabase_auth_admin
-- / supabase_storage_admin / supabase_admin / anon / authenticated / service_role …），
-- 且各管理角色密码已设为 POSTGRES_PASSWORD，故第 1 步仅为「重对齐」保险（幂等）。
-- 本脚本做三件事：
--   1) 把各管理角色密码重对齐为 POSTGRES_PASSWORD（与 compose 一致）；
--   2) 建立并授权 ordering / analytics 两个业务 schema，供 PostgREST 暴露；
--   3) 预建 _realtime schema（Realtime 迁移前置）。
--
-- 幂等：可重复执行。密码用 psql 变量 :'pgpass' 传入（见 README / gen-keys 调用）。
-- 严禁在此文件写入任何明文密码。
-- =============================================================================

\set ON_ERROR_STOP on

-- 1) 对齐管理角色密码（值由命令行 -v pgpass=... 注入，不落盘到本文件）
ALTER ROLE authenticator          WITH PASSWORD :'pgpass';
ALTER ROLE supabase_auth_admin    WITH PASSWORD :'pgpass';
ALTER ROLE supabase_storage_admin WITH PASSWORD :'pgpass';
ALTER ROLE supabase_admin         WITH PASSWORD :'pgpass';
ALTER ROLE pgbouncer              WITH PASSWORD :'pgpass';

-- 2) 业务 schema（Step 1 为空壳；Step 2 迁库后再灌入表与数据）
CREATE SCHEMA IF NOT EXISTS ordering;
CREATE SCHEMA IF NOT EXISTS analytics;

-- Realtime 迁移前置：_realtime schema 须预先存在（自托管常由 db 初始化脚本建）
CREATE SCHEMA IF NOT EXISTS _realtime;
ALTER SCHEMA _realtime OWNER TO supabase_admin;

-- PostgREST 以 authenticator 自省、切换到 anon/authenticated/service_role 执行
GRANT USAGE ON SCHEMA ordering, analytics TO anon, authenticated, service_role, authenticator;

-- 让后续在这两个 schema 建的表默认对三类角色可见（Step 2 迁库时表自带授权亦可）
ALTER DEFAULT PRIVILEGES IN SCHEMA ordering
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA analytics
  GRANT SELECT ON TABLES TO anon, authenticated, service_role;

-- 通知 PostgREST 重载 schema 缓存
NOTIFY pgrst, 'reload schema';
