#!/usr/bin/env bash
#
# 部署脚本（带回滚）—— 由 Jenkins 通过 SSH 调用
#
# 用法：
#   deploy.sh <完整镜像地址>
#   例：deploy.sh registry.example.com:5000/group/app:a1b2c3d
#
# 可通过环境变量覆盖：
#   APP_DIR      应用目录，默认 /opt/app
#   NGINX_DIR    独立的 nginx 编排目录（相对 APP_DIR），默认 deploy/nginx；不存在则跳过重启
#   HEALTH_URL   健康检查地址，默认 https://127.0.0.1/api/health/ready
#   KEEP_TAG     上一个成功版本的记录文件，默认 last_good_tag.txt
#
# 退出码约定：
#   0 = 部署成功
#   1 = 部署失败（已回滚或无需回滚，站点正常）
#   2 = 回滚后仍不健康，需要人工介入
#
# 三条设计原则（改动前请先读懂，见 docs/pitfalls.md）：
#
#   1. 先 pull 再改配置
#      镜像拉不到时直接退出，此时 .env 和容器都没动过。
#      反过来（先改配置再 pull）会留下「配置指向新镜像，但镜像不存在」的半死状态。
#
#   2. 回滚成功也返回非 0
#      站点恢复了，但这次发布是失败的。返回 0 会让「变更失败率」这个指标失真，
#      也会让值班的人以为一切正常。
#
#   3. 重建容器后必须重启 nginx
#      容器重建会分配新 IP，而 nginx 只在启动时解析 upstream 的容器名。
#      不重启就会一直连已消失的旧 IP，表现为「部署成功但站点 502」。
#
set -euo pipefail

IMAGE="${1:?用法: deploy.sh <镜像地址>}"

APP_DIR="${APP_DIR:-/opt/app}"
NGINX_DIR="${NGINX_DIR:-deploy/nginx}"
HEALTH_URL="${HEALTH_URL:-https://127.0.0.1/api/health/ready}"
KEEP_TAG="${KEEP_TAG:-last_good_tag.txt}"

cd "$APP_DIR"

PREV=""
[ -f "$KEEP_TAG" ] && PREV=$(cat "$KEEP_TAG")

echo "→ 目标镜像: $IMAGE"
echo "→ 当前基线: ${PREV:-（无）}"

apply() {
  local img="$1"

  # 先拉镜像：拉不到就直接失败，此时线上完全没被动过
  docker pull "$img" >/dev/null

  sed -i "s#^APP_IMAGE=.*#APP_IMAGE=${img}#" .env
  docker compose up -d --no-deps app

  # 重启入口层：容器 IP 变了，nginx 不会自己重新解析
  if [ -d "$NGINX_DIR" ]; then
    ( cd "$NGINX_DIR" && docker compose restart >/dev/null 2>&1 ) || \
      echo "  · nginx 重启失败（可能未使用独立编排，可忽略）" >&2
  fi
}

health() {
  local code="000"
  local i
  for i in $(seq 1 12); do
    code=$(curl -sk -o /dev/null -w "%{http_code}" "$HEALTH_URL" || true)
    [ "$code" = "200" ] && return 0
    echo "  等待就绪 ($i/12) HTTP $code"
    sleep 5
  done
  echo "  健康检查未通过，最后 HTTP $code" >&2
  return 1
}

apply "$IMAGE"

if health; then
  echo "$IMAGE" > "$KEEP_TAG"
  echo "✓ 部署成功: $IMAGE"
  exit 0
fi

echo "✗ 新版本健康检查未通过"

if [ -z "$PREV" ]; then
  echo "✗ 没有可回滚的基线，需要人工介入" >&2
  exit 1
fi

echo "↩ 回滚到 $PREV"
apply "$PREV"

if health; then
  echo "↩ 已回滚到 $PREV，站点已恢复（本次发布判定为失败）" >&2
  exit 1
fi

echo "✗ 回滚后仍不健康，需要人工介入" >&2
exit 2
