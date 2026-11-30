# 从零搭一套 CI/CD：新手全流程

> 目标：两台云服务器，从裸机到「改代码 → push → 4 分钟自动上线」，包含每一步的验证点。
> 适用：单人项目 / 学习环境，不需要 K8s，不需要多环境。
> 预计：**首次 6–8 小时**（含踩坑），熟练后 3 小时。

---

## 零、先想清楚三件事

### 1. 你要的「CI/CD」到底是哪一段

很多人说「我要做 CI/CD」，实际只做了 CI（构建）。两者的分界线是：

| 阶段 | 做什么 | 判断标准 |
|---|---|---|
| **CI**（持续集成） | 代码提交后自动跑测试、构建镜像、推仓库 | 有两个以上的人或机器在用同一个镜像 |
| **CD**（持续交付/部署） | 把镜像部署到服务器，并且**失败能回滚** | 改动能在没人操作的情况下到达用户 |

**只有做了回滚，才敢说自己有 CD。** 没有回滚的自动部署，是把「手工出错」换成了「自动出错还停不下来」。

### 2. 机器怎么分配

| 角色 | 规格 | 跑什么 |
|---|---|---|
| **CI 机** | 4C8G / 100G 盘 | GitLab + Jenkins + 镜像仓库 |
| **业务机** | 2C4G / 40G 盘 | 应用 + 数据库 + nginx |

> ⚠️ **磁盘比 CPU 更关键**。`npm ci` 会写几万个文件，`docker build` 要写镜像层，普通云盘（ESSD PL0，40G 只有 2120 IOPS）很容易被打满，表现是「整机假死、ssh 连不上」。能上 ESSD PL1 就上，一个月多十几块，省下的是排查时间。

### 3. 要不要域名

域名不是必需的，但强烈建议：

- 用 IP 访问 HTTPS，浏览器永远报「不安全」（证书是签给域名的，不含 IP）
- 面试演示时 `https://mall.example.com` 比 `https://1.2.3.4` 专业得多

境外机器（香港/新加坡）**不需要 ICP 备案**，解析过去就能用。

---

## 一、准备两台机器

### 1.1 开机器

- 同一 **VPC**、同一可用区（内网互通，后面 Jenkins 部署、业务机拉镜像都走内网）
- 记下两台的内网 IP，后文用 `<CI_PRIVATE_IP>` 和 `<APP_PRIVATE_IP>` 代指

### 1.2 安全组（最容易做错的一步）

**两台要分开建两个安全组**，不能共用 —— 安全组的规则是「组内所有实例共享」，共用一个组意味着给业务机开的 80 端口，CI 机也被动开了。

**CI 机组**：

| 协议 | 端口 | 授权对象 | 用途 |
|---|---|---|---|
| TCP | 22 | 你的公网 IP/32 | SSH 管理 |
| TCP | 8000 | 你的公网 IP/32 | GitLab 网页 |
| TCP | 8080 | 你的公网 IP/32 | Jenkins 网页 |
| TCP | 8000 | `<内网网段>` 如 10.0.1.0/24 | 业务机 clone 代码 |
| TCP | 8081 | `<内网网段>` | 业务机拉镜像 |
| TCP | 8081 | 你的公网 IP/32 | 你本地推测试镜像 |

**业务机组**：

| 协议 | 端口 | 授权对象 | 用途 |
|---|---|---|---|
| TCP | 80 | 0.0.0.0/0 | 网站对外 |
| TCP | 443 | 0.0.0.0/0 | HTTPS |
| TCP | 22 | 你的公网 IP/32 | 你登录 |
| TCP | 22 | `<CI_PRIVATE_IP>`/32 | Jenkins 部署进来 |

**绝对不要开的端口**：3306（MySQL）、6379（Redis）、3000（应用直连）、2375（Docker API）。这些只走 Docker 内部网络。

### 1.3 验证

业务机上：

```bash
ping -c 3 <CI_PRIVATE_IP>
curl -I --connect-timeout 5 http://<CI_PRIVATE_IP>:8000
```

- `ping` 通 + `Connection refused` → **正常**（网络通，只是服务还没起）
- `Connection timed out` → 安全组没放行，回去检查

> 记住这个区分：**`refused` = 端口通但没服务；`timed out` = 包被丢（防火墙拦）**。这一条能省下大量排查时间。

---

## 二、装 Docker（两台都装）

```bash
curl -fsSL https://get.docker.com | sh
systemctl enable --now docker
docker version && docker compose version
```

验收：`docker compose version` 输出 `v2.x`（插件形式，不是老的 `docker-compose`）。

### 加 swap

CI 机 8G 内存跑 GitLab（3.5G）+ Jenkins（1G）+ 构建（2G）会紧，swap 是兜底：

```bash
fallocate -l 4G /swapfile && chmod 600 /swapfile
mkswap /swapfile && swapon /swapfile
echo "/swapfile none swap sw 0 0" >> /etc/fstab
free -h
```

业务机用 2G。

> `free -h` 里 `Swap` 那行必须显示对应大小。重启后如果又变 0，说明 `/etc/fstab` 那行没写对。

---

## 三、CI 机：起 GitLab

```bash
mkdir -p /srv/gitlab/{config,logs,data}

docker run -d --name gitlab --hostname gitlab.local \
  -p 8000:80 -p 2222:22 --restart always \
  --shm-size 256m \
  -v /srv/gitlab/config:/etc/gitlab \
  -v /srv/gitlab/logs:/var/log/gitlab \
  -v /srv/gitlab/data:/var/opt/gitlab \
  gitlab/gitlab-ce:latest
```

**`--shm-size 256m` 不能省**。默认 64m 时 GitLab 会随机 502，而且日志里看不出原因。

### 等它就绪（3–5 分钟）

```bash
curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:8000
```

反复执行直到返回 `302`。

### 取初始密码

```bash
docker exec gitlab grep 'Password:' /etc/gitlab/initial_root_password
```

> 这个文件 **24 小时后自动删除**，立刻存到密码管理器。用户名 `root`。

### 建 Access Token

网页右上头像 → 编辑个人资料 → 访问令牌 → 生成令牌 → **遗留令牌**

勾选 scope：`api`、`read_repository`、`write_repository`

> 只显示一次，复制存好。后面 push 代码、Jenkins 拉代码都用它。

### 建空项目

New project → Create blank project → **不要勾** "Initialize repository with a README"

> 勾了的话远端会先有一个提交，本地 push 会被拒（`fetch first`），还得处理冲突。

### 推代码

```bash
cd 你的项目目录
git remote add gitlab http://<CI_PUBLIC_IP>:8000/root/项目名.git
git push gitlab 本地分支:main
```

认证：用户名 `root`，密码填那个 `glpat-` 开头的令牌。

---

## 四、CI 机：起镜像仓库

用 `registry:2` 就够了（100M 内存、5 分钟）。Harbor 有 UI 和权限管理，但要 2G 内存、30 分钟，学习阶段不值。

```bash
docker run -d --name registry -p 8081:5000 --restart always \
  -v /srv/registry:/var/lib/registry registry:2

curl http://127.0.0.1:8081/v2/_catalog
```

返回 `{"repositories":[]}` 就是正常的。

### 两台都要配 insecure-registries

registry 走 HTTP，Docker 默认只信任 HTTPS 仓库：

```bash
cat > /etc/docker/daemon.json <<'EOF'
{ "insecure-registries": ["<CI_PRIVATE_IP>:8081"] }
EOF
systemctl restart docker
docker info | grep -A2 "Insecure Registries"
```

> ⚠️ `systemctl restart docker` 会重启这台机器上**所有容器**。CI 机上 GitLab 要重新起来，等 2–3 分钟。

### 验证推送

业务机上：

```bash
docker pull hello-world
docker tag hello-world <CI_PRIVATE_IP>:8081/test/hello:1
docker push <CI_PRIVATE_IP>:8081/test/hello:1
docker rmi <CI_PRIVATE_IP>:8081/test/hello:1
docker pull <CI_PRIVATE_IP>:8081/test/hello:1
```

**删掉再拉**才能证明镜像真在仓库里，不是本地缓存。

---

## 五、业务机：把站跑起来

这一步必须先做 —— **没有部署目标，CD 无从谈起**。

### 5.1 clone 代码（走内网）

```bash
cd /opt
git clone http://<CI_PRIVATE_IP>:8000/root/项目名.git app
```

### 5.2 写 `.env`

```bash
cd /opt/app
cp .env.example .env
# 按项目需要改：数据库密码、应用密钥、镜像地址
chmod 600 .env
```

### 5.3 起数据库并导数据

```bash
docker compose up -d mysql redis
docker compose ps          # 等状态变 healthy
```

导入（**`-T` 不能少**，否则管道数据被终端吞掉，导完表是空的）：

```bash
gzip -dc /path/to/backup.sql.gz | docker compose exec -T mysql mysql -uroot -p'密码'
```

验收：查关键表行数，和备份时的基线对上。

### 5.4 起应用和入口

```bash
docker compose up -d
docker compose ps
curl -I http://127.0.0.1/
```

浏览器打开业务机公网 IP，能看到页面就成。

---

## 六、CI 机：起 Jenkins

```bash
mkdir -p /srv/jenkins && chown 1000:1000 /srv/jenkins

docker run -d --name jenkins -p 8080:8080 -p 50000:50000 --restart always \
  --group-add $(getent group docker | cut -d: -f3) \
  -v /srv/jenkins:/var/jenkins_home \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v $(which docker):/usr/bin/docker \
  jenkins/jenkins:lts-jdk17
```

三个关键参数：

| 参数 | 不写会怎样 |
|---|---|
| `chown 1000:1000` | 容器内用户是 uid 1000，目录属主不对启动即失败 |
| `--group-add docker的GID` | 容器内没权限访问 `docker.sock`，报 `permission denied` |
| `-v $(which docker)` | 容器里没有 docker 命令，报 `command not found` |

### 初始化

```bash
docker exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword
```

网页 `http://<CI_PUBLIC_IP>:8080` → 粘贴密码 → 安装推荐插件 → 建管理员账号。

### 补装 GitLab 插件

系统管理 → 插件 → 可用插件 → 搜 `GitLab`（**只装名字叫 GitLab 的那个**，不是 GitLab Authentication 或 Branch Source）→ 安装 → 重启。

### 配连接

系统管理 → 系统 → GitLab 区块：

| 字段 | 值 |
|---|---|
| Connection name | 随意，如 `gitlab-local` |
| GitLab host URL | `http://<CI_PRIVATE_IP>:8000` |
| Credentials | 需先建一个「GitLab API token」类型凭据 |

> 建凭据时**种类要选 `GitLab API token`**，不是「用户名及密码」。

点 Test Connection 必须显示 Success。

### 配三个凭据

系统管理 → 凭据 → 系统 → 全局凭据：

| ID | 类型 | 内容 |
|---|---|---|
| `gitlab-token` | 用户名及密码 | 用户名 `root` + `glpat-` 令牌（拉代码用） |
| `gitlab-api-token` | GitLab API token | 同一个令牌（插件回写状态用） |
| `deploy-ssh-key` | SSH 用户名及私钥 | 用户名 `root` + 部署私钥 |

**ID 必须手填**，不能留空。留空的话 Jenkins 会自动生成 UUID，Jenkinsfile 里引用不上。

生成部署密钥（在 CI 机上）：

```bash
ssh-keygen -t ed25519 -f ~/.ssh/deploy_key -N ""
ssh-copy-id -i ~/.ssh/deploy_key.pub root@<APP_PRIVATE_IP>
cat ~/.ssh/deploy_key    # 整段粘进部署凭据
```

---

## 七、写流水线

关键原则：**流水线定义放进仓库**（`Jenkinsfile`），不要写在 Jenkins 网页上 —— 服务器重建时网页配置会丢。

```groovy
pipeline {
  agent any

  options {
    buildDiscarder(logRotator(numToKeepStr: '20'))
    timeout(time: 20, unit: 'MINUTES')
    // 必须禁并发：一次 MR 合并会同时触发 push 和 MR 两个 webhook，
    // 两个构建抢同一个 workspace，后到的会撞 index.lock 直接失败
    disableConcurrentBuilds()
  }

  environment {
    REGISTRY      = 'registry.example.com:5000'   // ← 改成你的
    REPO          = 'group/app'
    BUSINESS_HOST = '10.0.1.12'                   // ← 业务机内网 IP
    PUBLIC_URL    = 'https://mall.example.com'    // ← 你的域名
    // docker run -v 需要宿主机路径，而 daemon 看不到容器内的 /var/jenkins_home，
    // 所以必须做这层映射。不要用 ${env.JOB_NAME}，environment 块求值时它是空的。
    HOST_WORKSPACE = '/srv/jenkins/workspace/你的Job名'
  }

  stages {
    stage('Test') {
      steps {
        sh '''
          set -e
          docker run --rm -v "$HOST_WORKSPACE":/app -w /app node:22-alpine \
            sh -c "npm ci --no-audit --no-fund && npm test"
        '''
      }
    }

    stage('Build') {
      steps {
        sh '''
          set -e
          TAG=$(git rev-parse --short HEAD)
          docker build -t $REGISTRY/$REPO:$TAG .
        '''
      }
    }

    stage('Push') {
      steps {
        sh '''
          set -e
          TAG=$(git rev-parse --short HEAD)
          docker push $REGISTRY/$REPO:$TAG
        '''
      }
    }

    stage('Deploy') {
      steps {
        withCredentials([sshUserPrivateKey(
            credentialsId: 'deploy-ssh-key',
            keyFileVariable: 'SSH_KEY')]) {
          sh '''
            set -e
            TAG=$(git rev-parse --short HEAD)
            chmod 600 "$SSH_KEY"
            ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
              root@$BUSINESS_HOST "/opt/app/deploy.sh $REGISTRY/$REPO:$TAG"
          '''
        }
      }
    }

    stage('Verify') {
      steps {
        sh '''
          TAG=$(git rev-parse --short HEAD)
          curl -s http://$REGISTRY/v2/$REPO/tags/list
          curl -sk -o /dev/null -w "线上 HTTP %{http_code}\n" $PUBLIC_URL
        '''
      }
    }
  }
}
```

> 用 `sshUserPrivateKey` 而不是 `sshagent`，是因为后者要额外装 SSH Agent 插件。用前者只依赖 Credentials Binding（默认就有）。

### 建 Job

新建任务 → 流水线 → Pipeline script from SCM → Git →

| 字段 | 值 |
|---|---|
| Repository URL | `http://<CI_PRIVATE_IP>:8000/root/项目名.git` |
| Credentials | `gitlab-token` |
| 分支说明符 | `*/main`（**不是 `*/master`**） |
| 脚本路径 | `Jenkinsfile` |

---

## 八、部署脚本（带回滚）

这是 CD 的核心。放到业务机 `/opt/app/deploy.sh`，并**同时提交进仓库**（否则服务器丢了就没了）。

```bash
#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:?用法: deploy.sh <镜像地址>}"
cd "$(dirname "$0")"

PREV=""
[ -f last_good_tag.txt ] && PREV=$(cat last_good_tag.txt)

apply() {
  local img="$1"
  docker pull "$img" >/dev/null          # 拉不到就直接失败，线上零改动
  sed -i "s#^APP_IMAGE=.*#APP_IMAGE=${img}#" .env
  docker compose up -d --no-deps app
  # 重建容器会换 IP，nginx 只在启动时解析 upstream 容器名，不重启会 502
  ( cd deploy/nginx && docker compose restart >/dev/null )
}

health() {
  local code="000"
  for i in $(seq 1 12); do
    code=$(curl -sk -o /dev/null -w "%{http_code}" https://127.0.0.1/api/health/ready || true)
    [ "$code" = "200" ] && return 0
    sleep 5
  done
  return 1
}

apply "$IMAGE"

if health; then
  echo "$IMAGE" > last_good_tag.txt
  echo "✓ 部署成功: $IMAGE"
  exit 0
fi

echo "✗ 新版本健康检查未通过"

[ -z "$PREV" ] && { echo "✗ 无可回滚基线，需人工介入" >&2; exit 1; }

echo "↩ 回滚到 $PREV"
apply "$PREV"

if health; then
  echo "↩ 已回滚到 $PREV，站点恢复（本次发布判定失败）" >&2
  exit 1                                # 站点好了，但发布失败了，Jenkins 必须标红
fi

echo "✗ 回滚后仍不健康，需人工介入" >&2
exit 2
```

### 三个设计要点

| 设计 | 原因 |
|---|---|
| **先 pull 再改 `.env`** | 拉不到镜像时线上完全没动过，不留「配置改了但镜像没有」的中间态 |
| **回滚成功也 `exit 1`** | 站点恢复了，但这次发布是失败的。返回 0 会让「变更失败率」这个指标失真 |
| **回滚失败 `exit 2`** | 和「发布失败但已恢复」区分开，值班的人一眼看出严重程度 |

---

## 九、让 push 自动触发

GitLab 项目 → 设置 → Webhooks → 添加：

| 字段 | 值 |
|---|---|
| URL | `http://<CI_PRIVATE_IP>:8080/project/<Job名>` |
| Secret token | Jenkins Job 触发器里 Generate 的那串 |
| 触发事件 | Push events |

### 如果报 `Invalid url given`

GitLab 默认**禁止 webhook 访问内网地址**（防 SSRF）。去：

管理 → 设置 → 网络 → 出站请求 → 勾选「允许来自 webhook 和集成的本地网络请求」→ 保存

### 如果报 `401 Invalid token`

Secret token 两边不一致。在 Jenkins 里重新 Generate，粘到 GitLab。

---

## 十、验收：端到端跑一次

改一行**用户能看见**的文案（比如首页 title），然后：

```bash
git checkout -b test/e2e
git add .
git commit -m "test: 验证 CD 生效"
git push gitlab test/e2e
```

网页提 MR → 合并 → Jenkins 自动跑 → 4 分钟后：

```bash
curl -s https://mall.example.com | grep -o "<title>[^<]*</title>"
```

标题变了 = **CD 真的通了**。

### 然后演练回滚（最重要的一步）

造一个启动即失败的镜像：

```bash
cat > /tmp/bad.Dockerfile <<'EOF'
FROM registry.example.com:5000/group/app:当前tag
HEALTHCHECK NONE
CMD ["sh", "-c", "exit 1"]
EOF
docker build -f /tmp/bad.Dockerfile -t registry.example.com:5000/group/app:broken .
docker push registry.example.com:5000/group/app:broken
```

业务机上：

```bash
/opt/app/deploy.sh registry.example.com:5000/group/app:broken
echo "退出码=$?"
```

期望：健康检查 12 次全 502 → 自动回滚 → 站点恢复 → **退出码 1**。

**没验证过回滚的 CD，等于没有 CD。**

---

## 十一、收尾清单

| 项 | 命令 | 为什么 |
|---|---|---|
| 每日备份 | cron + `mysqldump --single-transaction` | 数据是唯一不可再生的东西 |
| 备份异地 | 每周 `scp` 一份到本地 | 备份和数据库同盘，盘坏了一起没 |
| 分支保护 | GitLab → 设置 → 仓库 → 受保护分支，允许推送改「没有人」 | 强制走 MR，流水线才有门禁 |
| 钉钉通知 | `post` 段调 curl | 部署不用盯着 Jenkins |
| 证书续期 | 记到日历 | 90 天 DV 证书不会自动续，忘了就全站 HTTPS 报错 |

---

## 附：这套方案的已知边界

- 单机单环境，没有 staging → prod 的晋升
- 镜像仓库无认证，靠安全组限制内网访问
- 只有一条主干流水线，推功能分支也会触发构建（多余但无害）
- 没有 SBOM、镜像签名、多副本
- GitLab + Jenkins 同机，8G 内存是刚好够用的临界点

这些不是缺陷，是「学习环境」的合理取舍。真上生产该补的优先级是：**备份异地 → 镜像仓库认证 → 多环境 → SBOM**。
