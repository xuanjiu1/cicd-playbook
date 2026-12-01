# CI/CD Playbook

一套可以直接拿去用的 CI/CD 方案：**GitLab（代码）+ Jenkins（流水线）+ 私有镜像仓库 + 云主机（部署目标）**。

不是教程的复制粘贴，是在一台 4C8G 云主机上真跑起来、踩了 12 个坑之后整理出来的。

---

## 它解决什么问题

大多数「CI/CD 教程」停在「构建成功」这一步。真实的痛点在后面：

| 问题 | 这套方案的做法 |
|---|---|
| 部署到一半失败，站点挂着没人管 | 健康检查不通过 → **自动回滚到上一个版本**，实测 10 秒恢复 |
| 回滚时发现不知道「上一个好版本」是哪个 | 镜像 tag 用 commit sha，`last_good_tag.txt` 记录基线 |
| 业务机被构建吃掉所有内存 | **构建在 CI 机，业务机只 `pull`** |
| 部署成功了但站点 502 | 部署脚本里跟着重启 nginx（容器 IP 变了） |
| 一次合并跑出两个构建，一个必然失败 | `disableConcurrentBuilds()` |
| 服务器重建后流水线配置全丢 | 流水线用 `Jenkinsfile` 放在仓库里 |

---

## 目录结构

```
.
├── Jenkinsfile             五阶段流水线（Test → Build → Push → Deploy → Verify）
├── deploy.sh               部署脚本，带回滚（部署的核心逻辑在这里）
├── scripts/
│   └── notify.sh           钉钉构建通知
├── examples/
│   ├── Dockerfile          多阶段构建示例（含 HEALTHCHECK）
│   └── docker-compose.yml  应用编排示例（image 模式，不 build）
└── docs/
    ├── from-zero.md        从零配置全流程（11 章，每步带验证点）
    ├── pitfalls.md         12 个实际踩过的坑（现象/根因/诊断/解法）
    ├── standard.md         企业标准 9 要素对照与差距分析
    ├── cases.md            3 个完整排查案例（面试可直接讲）
    └── interview-cheatsheet.html   面试速记卡（A4 单页，可打印）
```

---

## 快速开始

### 1. 改 5 个值

`Jenkinsfile` 的 `environment` 块：

```groovy
REGISTRY       = 'registry.example.com:5000'   // 镜像仓库
REPO           = 'group/app'                   // 仓库路径
BUSINESS_HOST  = '10.0.1.12'                   // 部署目标内网 IP
PUBLIC_URL     = 'https://app.example.com'     // 对外地址
HOST_WORKSPACE = '/srv/jenkins/workspace/YOUR_JOB_NAME'  // 宿主机上的 workspace 路径
```

### 2. 准备 Jenkins 三个凭据

系统管理 → 凭据 → 系统 → 全局凭据：

| ID | 类型 | 内容 |
|---|---|---|
| `gitlab-token` | 用户名及密码 | Git 用户名 + 访问令牌 |
| `deploy-ssh-key` | SSH 用户名及私钥 | 目标机部署私钥 |
| `dingtalk-webhook` | 保密文本 | 钉钉机器人 webhook（可选） |

> ID 必须手填，留空会被自动命名成 UUID，Jenkinsfile 里引用不上。

### 3. 目标机放好部署脚本

```bash
mkdir -p /opt/app
cp deploy.sh /opt/app/ && chmod +x /opt/app/deploy.sh
cd /opt/app && git clone <你的仓库> .
cp .env.example .env   # 填 APP_IMAGE、数据库密码
```

### 4. 建 Job

新建任务 → 流水线 → **Pipeline script from SCM**

| 字段 | 值 |
|---|---|
| Repository URL | 你的仓库地址 |
| Credentials | `gitlab-token` |
| 分支说明符 | `*/main`（**不是 `*/master`**） |
| 脚本路径 | `Jenkinsfile` |

### 5. 配 webhook

GitLab 项目 → 设置 → Webhooks：

```
URL           http://<CI内网IP>:8080/project/<Job名>
Secret token  Jenkins 触发器里 Generate 的那串
触发事件      Push events
```

> 如果报 `Invalid url given`，去 **管理 → 设置 → 网络 → 出站请求**，勾选「允许来自 webhook 和集成的本地网络请求」。这是 GitLab 的 SSRF 防护，不是配置错误。

---

## 三个核心设计

### 1. 部署脚本先 pull 再改配置

```bash
docker pull "$img" >/dev/null      # ← 先拉
sed -i "s#^APP_IMAGE=.*#APP_IMAGE=${img}#" .env
docker compose up -d --no-deps app
```

镜像拉不到就直接退出，此时线上**完全没动过**。反过来（先改配置再 pull）会留下「配置指向不存在的镜像」的半死状态 —— 下次重启就起不来了。

### 2. 回滚成功也返回非 0

```bash
if health; then
  echo "↩ 已回滚到 $PREV，站点已恢复（本次发布判定为失败）" >&2
  exit 1        # ← 站点好了，但发布失败了
fi
```

返回 0 会让「变更失败率」这个 DORA 指标失真，也会让值班的人以为一切正常。

### 3. 重建容器后必须重启 nginx

```bash
docker compose up -d --no-deps app
( cd deploy/nginx && docker compose restart >/dev/null )
```

容器重建会分配**新 IP**，而 nginx 只在启动时解析一次 upstream 里的容器名。不重启就会一直连已消失的旧 IP —— 表现为「流水线全绿、容器 healthy，但站点 502」。

这个坑花了最久才定位，因为所有指标都显示正常。

---

## 实测数据（DORA 四指标）

| 指标 | 实测值 |
|---|---|
| 部署频率 | 单日 8 次 |
| 变更前置时间 | **3–4 分钟**（合并 → 线上生效） |
| 变更失败率 | 0 / 8（真实变更） |
| 恢复时间 MTTR | **约 10 秒**（自动回滚） |

> 回滚是实测过的：推一个启动即崩溃的镜像，健康检查 12 次全 502 → 自动回滚 → 站点恢复 → Jenkins 标红，退出码 1。
>
> **没验证过回滚的 CI/CD，等于没有回滚能力。**

---

## 文档

| 文档 | 什么时候看 |
|---|---|
| [docs/from-zero.md](docs/from-zero.md) | 第一次搭建，从开机器开始照着做 |
| [docs/pitfalls.md](docs/pitfalls.md) | 出问题了，先在这里查 |
| [docs/standard.md](docs/standard.md) | 想知道「企业里标准的长什么样」，或准备面试 |
| [docs/cases.md](docs/cases.md) | 准备面试，要能讲出「你遇到过什么问题、怎么解决的」 |
| [docs/interview-cheatsheet.html](docs/interview-cheatsheet.html) | 面试前 5 分钟扫一眼，A4 可打印 |

`docs/pitfalls.md` 里前四条是「看日志完全看不出原因」的那类，值得单独看：

1. 整机假死 → **云盘 IOPS 打满**（不是内存也不是 CPU）
2. 部署成功但 502 → **nginx 缓存了容器 IP**
3. 一次合并跑两个构建 → 抢 workspace 撞 `index.lock`
4. `${env.GIT_COMMIT}` 是空的 → **Pipeline 的求值时机**

---

## 适用边界

这套方案是「两三台机器、单人或小团队、不需要 K8s」的场景。刻意没做的事：

| 没做 | 原因 | 什么时候该补 |
|---|---|---|
| 多环境晋升（staging → prod） | 单机只有一个环境 | 有真实用户后 |
| 蓝绿 / 金丝雀 | 需要双份资源 | 停机不可接受时 |
| SBOM / 镜像签名 | 学习成本高，收益在合规场景 | 有供应链安全要求时 |
| 镜像仓库认证 | 靠安全组限制内网访问 | 多团队共用仓库时 |
| K8s | 三台机器用不上 | 实例数超过 10 台 |

真上生产的补齐顺序：**备份异地 → 镜像仓库认证 → 多环境 → SBOM**。

---

## 技术栈

- GitLab CE（Docker，代码托管 + MR 门禁）
- Jenkins LTS（Docker，流水线引擎）
- registry:2（私有镜像仓库，100M 内存）
- Docker Compose（应用编排）
- 云主机 ×2：4C8G（CI）+ 2C4G（业务）

单机资源占用：GitLab 3.5G + Jenkins 1G + registry 0.1G ≈ 4.6G。

> 注意：CI 负载的瓶颈通常是**磁盘 IOPS**，不是 CPU 或内存。`npm ci` 写几万个小文件，普通云盘（ESSD PL0，2120 IOPS）会被打满导致整机假死。选机器时先看 IOPS 上限。

---

## License

MIT

