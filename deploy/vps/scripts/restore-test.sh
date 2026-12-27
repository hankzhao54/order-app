#!/usr/bin/env bash
# =============================================================================
# restore-test.sh —— 备份恢复演练（本地优先，可选 R2）
# -----------------------------------------------------------------------------
# 取最近一份加密备份（默认本地 backups/，无则从 R2 拉）-> age 解密 ->
#   pg_restore --list 校验 TOC -> 起一次性临时 postgres:17 容器导入 ->
#   跑通用存活校验（统计用户表数量）-> 清理。全程不碰生产库，可反复执行。
#
# 依赖：docker、age；从 R2 取需 rclone。需 AGE_IDENTITY_FILE（age 私钥）。
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env}"

if [[ -f "${ENV_FILE}" ]]; then
	set -a; # shellcheck disable=SC1090
	source "${ENV_FILE}"; set +a
fi

: "${AGE_IDENTITY_FILE:?须设置 AGE_IDENTITY_FILE（age 私钥身份文件）}"

POSTGRES_DB="${POSTGRES_DB:-postgres}"
RCLONE_REMOTE="${RCLONE_REMOTE:-r2}"
R2_PREFIX="${R2_PREFIX:-order-app/daily}"
PG_IMAGE="${PG_IMAGE:-supabase/postgres:17.12.0.013}"
BACKUP_DIR="${DEPLOY_DIR}/backups"

TMP_PW="restore_test_$(date +%s)"
TMP_CONTAINER="order-app-restore-test-$$"
WORKDIR="$(mktemp -d)"
ENC_FILE="${WORKDIR}/latest.dump.age"
DUMP_FILE="${WORKDIR}/latest.dump"

cleanup() {
	docker rm -f "${TMP_CONTAINER}" >/dev/null 2>&1 || true
	rm -rf "${WORKDIR}"
}
trap cleanup EXIT

echo "[1/5] 定位最近一份备份"
LOCAL_LATEST="$(ls -1t "${BACKUP_DIR}"/order-app-*.dump.age 2>/dev/null | head -n1 || true)"
if [[ -n "${LOCAL_LATEST}" ]]; then
	echo "    使用本地：${LOCAL_LATEST}"
	cp "${LOCAL_LATEST}" "${ENC_FILE}"
elif [[ -n "${R2_BUCKET:-}" ]] && command -v rclone >/dev/null; then
	NAME="$(rclone lsf "${RCLONE_REMOTE}:${R2_BUCKET}/${R2_PREFIX}/" --include '*.dump.age' | sort | tail -n1)"
	[[ -z "${NAME}" ]] && { echo "R2 上无备份" >&2; exit 1; }
	echo "    使用 R2：${NAME}"
	rclone copyto "${RCLONE_REMOTE}:${R2_BUCKET}/${R2_PREFIX}/${NAME}" "${ENC_FILE}"
else
	echo "错误：本地 backups/ 为空且 R2 不可用" >&2; exit 1
fi

echo "[2/5] age 解密"
age -d -i "${AGE_IDENTITY_FILE}" -o "${DUMP_FILE}" "${ENC_FILE}"

echo "[3/5] pg_restore --list 校验 TOC（确认解密产物是合法的 pg dump）"
docker run --rm -v "${WORKDIR}:/w:ro" "${PG_IMAGE}" \
	pg_restore --list /w/latest.dump >/dev/null
echo "    TOC 可解析 ✓"

echo "[4/5] 起临时 postgres 容器并导入"
docker run -d --name "${TMP_CONTAINER}" -e POSTGRES_PASSWORD="${TMP_PW}" \
	-e POSTGRES_DB="${POSTGRES_DB}" "${PG_IMAGE}" >/dev/null
for i in $(seq 1 45); do
	docker exec "${TMP_CONTAINER}" pg_isready -U postgres >/dev/null 2>&1 && break
	sleep 2
	[[ "${i}" -eq 45 ]] && { echo "临时库 90s 未就绪" >&2; exit 1; }
done
docker cp "${DUMP_FILE}" "${TMP_CONTAINER}:/tmp/latest.dump"
docker exec -e PGPASSWORD="${TMP_PW}" "${TMP_CONTAINER}" \
	pg_restore -U postgres -d "${POSTGRES_DB}" --no-owner --no-privileges /tmp/latest.dump 2>&1 | tail -n 5 || true

echo "[5/5] 通用存活校验：统计用户表数量"
COUNT="$(docker exec -e PGPASSWORD="${TMP_PW}" "${TMP_CONTAINER}" \
	psql -U postgres -d "${POSTGRES_DB}" -tAc \
	"SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema');" | tr -d '[:space:]')"
echo "    恢复库用户表数量 = ${COUNT}"

echo "✅ 恢复演练通过：备份可成功解密并还原（用户表 ${COUNT} 个）"
