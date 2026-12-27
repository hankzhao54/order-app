#!/usr/bin/env bash
# =============================================================================
# gen-keys.sh —— 生成 .env 的全部高强度随机密钥与 API JWT（HS256）
# -----------------------------------------------------------------------------
# 生成项：POSTGRES_PASSWORD / JWT_SECRET / SECRET_KEY_BASE / RELEASE_COOKIE /
#   REALTIME_DB_ENC_KEY，以及用 JWT_SECRET 签发的 ANON_KEY / SERVICE_ROLE_KEY，
#   并用 age-keygen 生成备份密钥对（私钥存 secrets/age-key.txt，chmod 600）。
# 结果写入同目录上级的 .env（chmod 600）。R2 凭证留空（待老板补）。
#
# 安全：本脚本绝不把任何密钥明文打印到 stdout/日志，只报「已生成/已写入」。
# 依赖：openssl、age-keygen(age)。
#
# 用法（在 deploy/vps 下）：bash scripts/gen-keys.sh [--force] [--domain <域名>]
#   --force   覆盖已存在的 .env（默认拒绝，避免误清密钥）
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${DEPLOY_DIR}/.env"
SECRETS_DIR="${DEPLOY_DIR}/secrets"
AGE_KEY_FILE="${SECRETS_DIR}/age-key.txt"

FORCE=0
DOMAIN="aio.101bistro.hu"
while [[ $# -gt 0 ]]; do
	case "$1" in
		--force) FORCE=1; shift ;;
		--domain) DOMAIN="$2"; shift 2 ;;
		*) echo "未知参数：$1" >&2; exit 2 ;;
	esac
done

if [[ -f "${ENV_FILE}" && "${FORCE}" -ne 1 ]]; then
	echo "拒绝：${ENV_FILE} 已存在。确认要重新生成请加 --force（会覆盖现有密钥）。" >&2
	exit 1
fi

command -v openssl    >/dev/null || { echo "缺少 openssl" >&2; exit 1; }
command -v age-keygen >/dev/null || { echo "缺少 age-keygen（apt install age）" >&2; exit 1; }

# --- base64url（无填充），用于 JWT ---
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

sign_jwt() {
	# $1=role
	local role="$1" header payload now exp data sig
	now="$(date +%s)"
	exp="$((now + 3600 * 24 * 365 * 10))"   # 10 年
	header="$(printf '%s' '{"alg":"HS256","typ":"JWT"}' | b64url)"
	payload="$(printf '{"role":"%s","iss":"supabase","iat":%s,"exp":%s}' "${role}" "${now}" "${exp}" | b64url)"
	data="${header}.${payload}"
	sig="$(printf '%s' "${data}" | openssl dgst -binary -sha256 -hmac "${JWT_SECRET}" | b64url)"
	printf '%s.%s' "${data}" "${sig}"
}

# --- 随机密钥 ---
POSTGRES_PASSWORD="$(openssl rand -base64 36 | tr -d '\n/+=' | cut -c1-40)"
JWT_SECRET="$(openssl rand -base64 48 | tr -d '\n')"
SECRET_KEY_BASE="$(openssl rand -base64 48 | tr -d '\n/+=' | cut -c1-64)"
RELEASE_COOKIE="$(openssl rand -hex 28)"
REALTIME_DB_ENC_KEY="$(openssl rand -hex 8)"   # 16 字符

ANON_KEY="$(sign_jwt anon)"
SERVICE_ROLE_KEY="$(sign_jwt service_role)"

# --- age 备份密钥对 ---
mkdir -p "${SECRETS_DIR}"
chmod 700 "${SECRETS_DIR}"
if [[ -f "${AGE_KEY_FILE}" && "${FORCE}" -ne 1 ]]; then
	echo "保留已存在的 age 私钥：${AGE_KEY_FILE}"
else
	age-keygen -o "${AGE_KEY_FILE}" >/dev/null 2>&1
	chmod 600 "${AGE_KEY_FILE}"
fi
AGE_PUBLIC_KEY="$(age-keygen -y "${AGE_KEY_FILE}")"

# --- 写 .env（umask 保证 600）---
umask 177
cat > "${ENV_FILE}" <<ENV
# 本文件由 scripts/gen-keys.sh 生成，含机密，勿提交、勿打印。chmod 600。
DOMAIN=${DOMAIN}

POSTGRES_DB=postgres
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}

JWT_SECRET=${JWT_SECRET}
ANON_KEY=${ANON_KEY}
SERVICE_ROLE_KEY=${SERVICE_ROLE_KEY}

REALTIME_DB_ENC_KEY=${REALTIME_DB_ENC_KEY}
SECRET_KEY_BASE=${SECRET_KEY_BASE}
RELEASE_COOKIE=${RELEASE_COOKIE}

STORAGE_TENANT_ID=stub
REGION=stub
GLOBAL_S3_BUCKET=stub

# R2 远端推送：待老板补齐以下 4 项后，backup.sh 自动启用远端上传
R2_BUCKET=
R2_PREFIX=order-app/daily
R2_ACCESS_KEY_ID=
R2_SECRET_ACCESS_KEY=
R2_ENDPOINT=
RCLONE_REMOTE=r2

AGE_PUBLIC_KEY=${AGE_PUBLIC_KEY}
AGE_IDENTITY_FILE=${AGE_KEY_FILE}

HEALTHCHECK_URL=

DB_CONTAINER=order-app-db
ENV
chmod 600 "${ENV_FILE}"

echo "已生成并写入 ${ENV_FILE}（chmod 600）"
echo "已生成 age 备份密钥对；私钥：${AGE_KEY_FILE}（chmod 600，请离线妥存一份）"
echo "已签发 ANON_KEY / SERVICE_ROLE_KEY（role=anon / service_role, HS256, 10 年）"
echo "R2 四项凭证留空（待老板补）。如需远端备份，填 .env 的 R2_* 后再跑 rclone config。"
