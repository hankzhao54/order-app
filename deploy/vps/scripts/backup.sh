#!/usr/bin/env bash
# =============================================================================
# backup.sh —— 每日加密备份：pg_dump -> age 加密 -> 本地留存 (+ 可选 R2 推送)
# -----------------------------------------------------------------------------
# 流程：pg_dump -Fc -Z6  ->  age 公钥加密  ->  写本地 backups/  ->
#       若 R2 凭证齐全则 rclone 上传，否则跳过并提示「待补」  ->  健康心跳(可选)
#
# 失败即退出（set -euo pipefail），临时明文 dump 在退出时清理（trap）。
# 依赖：docker、age；R2 推送另需 rclone。配置读取同目录上级的 .env。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env}"

if [[ -f "${ENV_FILE}" ]]; then
	set -a; # shellcheck disable=SC1090
	source "${ENV_FILE}"; set +a
fi

: "${POSTGRES_PASSWORD:?须在 .env 设置 POSTGRES_PASSWORD}"
: "${AGE_PUBLIC_KEY:?须在 .env 设置 AGE_PUBLIC_KEY}"

POSTGRES_DB="${POSTGRES_DB:-postgres}"
DB_CONTAINER="${DB_CONTAINER:-order-app-db}"
RCLONE_REMOTE="${RCLONE_REMOTE:-r2}"
R2_PREFIX="${R2_PREFIX:-order-app/daily}"
BACKUP_DIR="${DEPLOY_DIR}/backups"
RETAIN_DAYS="${RETAIN_DAYS:-14}"

mkdir -p "${BACKUP_DIR}"; chmod 700 "${BACKUP_DIR}"
TS="$(date +%Y%m%d-%H%M%S)"
ENC_FILE="${BACKUP_DIR}/order-app-${TS}.dump.age"
WORKDIR="$(mktemp -d)"
DUMP_FILE="${WORKDIR}/order-app-${TS}.dump"

cleanup() { rm -rf "${WORKDIR}"; }
trap cleanup EXIT

on_error() {
	[[ -n "${HEALTHCHECK_URL:-}" ]] && curl -fsS -m 10 --retry 3 "${HEALTHCHECK_URL}/fail" >/dev/null 2>&1 || true
}
trap on_error ERR

echo "[1/4] pg_dump (custom, -Z6) -> 临时明文"
docker exec -e PGPASSWORD="${POSTGRES_PASSWORD}" "${DB_CONTAINER}" \
	pg_dump -U postgres -d "${POSTGRES_DB}" -Fc -Z6 > "${DUMP_FILE}"

echo "[2/4] age 加密 -> ${ENC_FILE}"
age -r "${AGE_PUBLIC_KEY}" -o "${ENC_FILE}" "${DUMP_FILE}"
rm -f "${DUMP_FILE}"   # 加密后立即删明文

echo "[3/4] R2 远端推送"
if [[ -n "${R2_BUCKET:-}" && -n "${R2_ACCESS_KEY_ID:-}" && -n "${R2_SECRET_ACCESS_KEY:-}" && -n "${R2_ENDPOINT:-}" ]]; then
	if command -v rclone >/dev/null; then
		rclone copyto "${ENC_FILE}" \
			"${RCLONE_REMOTE}:${R2_BUCKET}/${R2_PREFIX}/order-app-${TS}.dump.age" \
			--s3-no-check-bucket
		echo "    已上传至 ${RCLONE_REMOTE}:${R2_BUCKET}/${R2_PREFIX}/"
	else
		echo "    跳过：未安装 rclone（apt install rclone 后配置 remote）"
	fi
else
	echo "    跳过：R2 凭证未齐（待老板补 R2_BUCKET/ACCESS_KEY_ID/SECRET/ENDPOINT）。本地加密备份已完成。"
fi

echo "[4/4] 本地保留策略：删除 ${RETAIN_DAYS} 天前的本地加密备份"
find "${BACKUP_DIR}" -name 'order-app-*.dump.age' -type f -mtime "+${RETAIN_DAYS}" -delete || true

[[ -n "${HEALTHCHECK_URL:-}" ]] && curl -fsS -m 10 --retry 3 "${HEALTHCHECK_URL}" >/dev/null 2>&1 || true

echo "备份完成：$(basename "${ENC_FILE}")"
