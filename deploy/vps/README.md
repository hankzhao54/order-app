# Order App v2 —— VPS 全栈 Supabase 部署手册（Route A）

面向 **Netcup VPS 1000 G12.5（4 核 / 8 GB / 128 GB）**、IPv4 `159.195.25.4`、域名 `aio.101bistro.hu` 的单机一键部署包。

**七容器全栈**（对外仅 Caddy 的 80/443）：

| 组件 | 镜像（已 pin tag） | 内存上限 | 说明 |
| --- | --- | --- | --- |
| `db` | `supabase/postgres:17.12.0.013` | 5 GB | PG 17.12，仅 `127.0.0.1:5432`；保留镜像 `wal_level=logical` 与 `shared_preload_libraries` |
| `rest` | `postgrest/postgrest:v12.2.3` | 256 MB | 仅暴露 `ordering,public,analytics` |
| `auth` | `supabase/gotrue:v2.158.1` | 256 MB | `GOTRUE_DISABLE_SIGNUP=true`、`API_EXTERNAL_URL=https://<域名>/auth/v1` |
| `realtime` | `supabase/realtime:v2.196.0` | 512 MB | 订单/厨房实时刷新 |
| `storage` | `supabase/storage-api:v1.112.46` | 256 MB | 本地磁盘文件后端（recipe-images），不启用 imgproxy |
| `functions` | `supabase/edge-runtime:v1.84.1` | 512 MB | 挂载 `admin-create-user` |
| `caddy` | `caddy:2.8.4` | 128 MB | 自动 HTTPS，五路 API 分流 + 前端 SPA |

内存预算 ≈ **6.9 GB**，余量 ~1.1 GB 留给宿主与备份。

> ⚠️ 安全红线：PostgREST 只暴露 `ordering,public,analytics`。
> **严禁**把 `fruitsys` / `fruitsys_raw` / `sync_ops` 加入 `PGRST_DB_SCHEMAS`。

---

## 0. 前置
- Ubuntu/Debian，装好 Docker Engine + Compose v2（`docker compose version`）。
- 备份依赖：`sudo apt-get install -y age rclone curl`。
- 域名 A 记录指向本机 IPv4，`dig +short aio.101bistro.hu` 应返回 `159.195.25.4`。

## 1. 放置部署包
统一部署目录 `/opt/order-app`：
```bash
sudo mkdir -p /opt/order-app && sudo chown "$USER" /opt/order-app
# 把本仓库 deploy/vps 内容放到 /opt/order-app/deploy/vps
cd /opt/order-app/deploy/vps
```

前端构建产物放到 `./www/dist`（Caddy 的 SPA 根目录）：
```bash
mkdir -p www/dist   # 将前端 npm run build 的 dist/ 内容拷入
```

Edge Functions：把仓库 `supabase/functions/admin-create-user` 放到
`./volumes/functions/admin-create-user`，并确保本包的 `functions/main` 也在
`./volumes/functions/main`（compose 挂载 `./volumes/functions`）：
```bash
mkdir -p volumes/functions
cp -r functions/main volumes/functions/main
cp -r <repo>/supabase/functions/admin-create-user volumes/functions/admin-create-user
```

## 2. 生成密钥（写入 .env，chmod 600）
```bash
bash scripts/gen-keys.sh --domain aio.101bistro.hu
```
自动生成 `POSTGRES_PASSWORD` / `JWT_SECRET` / `SECRET_KEY_BASE` / `RELEASE_COOKIE` /
`REALTIME_DB_ENC_KEY`，并用 `JWT_SECRET` 签发 `ANON_KEY` / `SERVICE_ROLE_KEY`，
生成 age 备份密钥对（私钥 `secrets/age-key.txt`，600）。R2 四项凭证留空（待补）。
脚本不打印任何密钥明文。

## 3. 静态 busybox（供 PostgREST 健康检查）
postgrest 镜像为 distroless（无 sh/wget/curl），健康检查用一个静态 busybox：
```bash
mkdir -p bin
docker create --name bbx busybox:musl >/dev/null
docker cp bbx:/bin/busybox bin/busybox
docker rm bbx >/dev/null
chmod +x bin/busybox
```
（`bin/` 已被 `.gitignore` 忽略，不入库。）

## 4. 启动
```bash
docker compose up -d
docker compose ps        # 七个服务应 running / healthy
```

## 5. 对齐 DB 角色密码 + 建业务 schema（首次）
镜像已把各管理角色密码设为 `POSTGRES_PASSWORD`；本步建业务/`_realtime` schema 并
对齐密码。因 supautils 限制「保留角色」仅超级用户可改，须以超级用户 `supabase_admin`
执行（宿主无需装 psql，走容器内）：
```bash
source .env
docker exec -i order-app-db psql -U supabase_admin -d postgres \
  -v ON_ERROR_STOP=1 -v pgpass="$POSTGRES_PASSWORD" \
  -f - < db/init/00-roles-schemas.sql
docker compose restart rest realtime   # 刷新 schema 缓存 / 触发 realtime 迁移
```

## 6. 跑数据库迁移（Step 2，待老板授权后另行）
迁移在仓库 `supabase/migrations/`。经本机 `127.0.0.1:5432`（或容器内）执行：
```bash
for f in <repo>/supabase/migrations/*.sql; do
  docker exec -i order-app-db psql -U supabase_admin -d postgres < "$f"
done
```

## 7. 备份 systemd timer
```bash
sudo cp systemd/order-app-backup.service /etc/systemd/system/
sudo cp systemd/order-app-backup.timer   /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now order-app-backup.timer
systemctl list-timers order-app-backup.timer   # 次日 05:15 Europe/Budapest
```
每日 **05:15 (Europe/Budapest)** 执行：`pg_dump -Fc` → `age` 加密 → 本地 `backups/`
留存（保留 14 天）→ 若 R2 凭证齐全则 `rclone` 上传，否则跳过并提示待补。

R2 凭证到位后：填 `.env` 的 `R2_*`，再
```bash
rclone config create r2 s3 provider=Cloudflare \
  access_key_id="$R2_ACCESS_KEY_ID" secret_access_key="$R2_SECRET_ACCESS_KEY" \
  endpoint="$R2_ENDPOINT"
```

## 8. 恢复演练（务必定期）
```bash
bash scripts/restore-test.sh
```
取最近一份加密备份（本地优先）→ `age` 解密 → `pg_restore --list` 校验 TOC →
起一次性临时 `supabase/postgres:17` 容器导入 → 统计用户表数量。不碰生产库。

---

## 路由与端口小结
- 对外只有 `caddy` 的 **80 / 443（含 HTTP/3 UDP 443）**。
- `db` 仅 `127.0.0.1:5432`；其余服务只在内部 `backend` 网络，不发布端口。
- Caddy：`/rest/v1/*`→PostgREST，`/auth/v1/*`→GoTrue，`/realtime/v1/*`→Realtime
  （`/api/*` 原样、其余重写到 `/socket`），`/storage/v1/*`→Storage，
  `/functions/v1/*`→Edge Runtime，其余→前端 SPA。

## 冒烟校验
```bash
docker compose config                                   # compose 语法
caddy validate --config caddy/Caddyfile --adapter caddyfile  # 若本机有 caddy
curl -I https://aio.101bistro.hu/auth/v1/health
curl -I https://aio.101bistro.hu/rest/v1/
curl -I https://aio.101bistro.hu/storage/v1/status
curl -I -H "Authorization: Bearer $ANON_KEY" \
  https://aio.101bistro.hu/realtime/v1/api/tenants/realtime-dev/health
curl -I https://aio.101bistro.hu/functions/v1/admin-create-user
ss -tlnp | grep 5432                                    # 应仅 127.0.0.1:5432
```
