# 示例 Dockerfile（Node.js 多阶段构建）
#
# 三个要点，对应流水线里的 Test / Build / Verify 三个阶段：
#   1. 依赖层单独 COPY package*.json —— 代码变了但依赖没变时命中缓存，构建从 60s 降到 5s
#   2. 用 --omit=dev 只装生产依赖 —— 镜像从 300M 降到 80M 量级
#   3. 带 HEALTHCHECK —— 让 docker 自己就能判断容器是否可用，deploy.sh 依赖它

# ---------- 阶段 1：装依赖 ----------
FROM node:22-alpine AS deps
WORKDIR /app
COPY package*.json ./
# --ignore-scripts 防止 postinstall 里的钩子在 CI 环境乱跑（比如 git hooks 安装）
RUN npm ci --omit=dev --ignore-scripts && npm cache clean --force

# ---------- 阶段 2：运行镜像 ----------
FROM node:22-alpine

# 时区：不设的话容器内是 UTC，日志里 17:04 实际是凌晨 01:04，排查时容易看错
RUN apk add --no-cache tzdata \
 && cp /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
 && echo "Asia/Shanghai" > /etc/timezone

WORKDIR /app

COPY --from=deps /app/node_modules ./node_modules
COPY package*.json ./
COPY server ./server
COPY public ./public

ENV NODE_ENV=production \
    PORT=3000 \
    TZ=Asia/Shanghai

# 以非 root 运行。镜像自带的 node 用户 uid 是 1000
USER node

EXPOSE 3000

# start-period 要给够：应用连数据库、预热缓存都需要时间，
# 太短会导致容器刚启动就被判定 unhealthy，反而触发回滚
HEALTHCHECK --interval=30s --timeout=5s --start-period=40s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||3000)+'/api/health/ready').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

CMD ["node", "server/index.js"]
