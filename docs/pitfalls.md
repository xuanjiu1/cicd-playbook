# 搭 CI/CD 踩过的 12 个坑

> 全部是实际踩过、花时间排查过的。每条记录：现象 → 根因 → 解法 → 教训。
> 按「排查难度」从高到低排，前几条是那种「看日志完全看不出原因」的。

---

## 坑 1 · 整机假死：ssh 连不上，GitLab 一直转圈

**现象**

合并 MR 时，GitLab 页面一直 loading，终端 `Connection timed out`，Workbench 网页终端也进不去。重启后恢复正常，但过一阵又犯。

**根因**

云盘 IOPS 被打满。当时的盘是 **ESSD PL0，40G，IOPS 上限 2120**。同一时刻有五个写入源：

| 写入源 | IO 特征 |
|---|---|
| `docker build` 写镜像层 | 大块顺序写 |
| `npm ci` 解压 node_modules | **几万个小文件随机写**（元凶） |
| GitLab 合并（PostgreSQL + Gitaly） | 随机小 IO |
| registry 收镜像 blob | 大块写 |
| swap 换页 | 如果内存也紧张，会雪上加霜 |

IO 队列排满后，sshd 想读配置、Docker 想写日志，全部堵在队列里 —— 表现就像死机。

**怎么确诊**

```bash
vmstat 2 5        # 看 wa 列（IO 等待百分比），持续 >30% 就是它
dmesg -T | tail   # 有没有 Out of memory
```

阿里云控制台还会发**「实例云盘读写受限」**告警，这条告警基本能直接定性。

**解法**

- 短期：清理构建缓存（`docker builder prune -af`）、清理悬空镜像、限制并发构建
- 根本：**升级云盘到 ESSD PL1**（40G 从 2120 IOPS 提到 50000，月费多十几块）
- 或者：把 GitLab 换成 Gitea（3.5G 内存降到 200M，IO 几乎为零）

**教训**

> **CI 负载的瓶颈通常不是 CPU 也不是内存，是磁盘 IOPS。**
> 开机器时看「IOPS 上限」，比看核数有用。`npm ci` 这种「写几万小文件」的操作对普通云盘是重击。

---

## 坑 2 · 部署成功了，但站点 502 打不开

**现象**

流水线五个 stage 全绿，`docker inspect` 显示容器跑的是新镜像，容器 healthy，但浏览器打不开站点。业务机上 `curl 127.0.0.1` 返回 200。

**根因**

`docker compose up -d --no-deps app` 会**重建容器**，新容器拿到**新的内网 IP**。

而 nginx 的 upstream 写的是容器名：

```nginx
upstream mall {
    server app:3000;
}
```

**nginx 只在启动时解析一次容器名，之后不会自动更新。** 容器重建后，nginx 还在连那个已经消失的旧 IP → 502。

**解法**

部署脚本里加一步（最简单可靠）：

```bash
docker compose up -d --no-deps app
( cd deploy/nginx && docker compose restart >/dev/null )
```

更彻底的解法是让 nginx 动态解析：

```nginx
upstream mall {
    zone mall_backend 64k;
    server app:3000 resolve;
    resolver 127.0.0.11 valid=10s;   # Docker 内置 DNS
}
```

但 `resolve` 参数需要 nginx 1.27.3+，且改配置要动 nginx.conf，不如重启来得稳。

**教训**

> **容器重建 ≠ 内部状态自动同步。** 任何缓存了「容器 IP」或「DNS 解析结果」的组件（nginx、HAProxy、应用连接池）都需要额外的刷新机制。

---

## 坑 3 · 一次合并跑出两个构建，其中一个必然失败

**现象**

点一次「合并」，Jenkins 构建历史里出现两条记录，时间戳一样：

```
#16 ✗  Started by GitLab push by Administrator
#17 ✓  Triggered by GitLab Merge Request #2
```

失败的报错是 `fatal: Unable to create '.../index.lock': File exists`。

**根因**

GitLab 合并时发**两个** webhook 事件：

| 事件 | 触发 |
|---|---|
| Push event（main 多了 merge commit） | 构建 A |
| Merge Request event（MR 变成 merged） | 构建 B |

两个构建**同时**跑，抢同一个 workspace 目录。git 做 checkout 会创建 `index.lock`，第二个撞上锁就失败。

**解法**

Jenkinsfile 里禁并发：

```groovy
options {
  disableConcurrentBuilds()   // 第二个构建排队，不并行
}
```

再配合去掉重复的事件订阅（Push 已经覆盖了合并场景，MR 事件可取消）。

**教训**

> **CI 的并发控制是必选项，不是优化项。**
> 两个构建共用同一份 workspace、同一个端口、同一个数据库时，并行必然出事。默认应该「禁止并发」，只在确实互不干扰时才放开。

---

## 坑 4 · Jenkinsfile 里 `${env.GIT_COMMIT}` 是空的

**现象**

`environment` 块里写了：

```groovy
environment {
  IMAGE_TAG = "${env.GIT_COMMIT.take(7)}"
}
```

构建时镜像 tag 变成空，或者 `docker build -t repo/app:` 直接报错。

同样的问题也出现在 `${env.JOB_NAME}`、`${env.BRANCH_NAME}` 上。

**根因**

**Declarative Pipeline 的 `environment` 块在「进入任何 stage 之前」就求值完了。**

那时候代码还没 checkout（`GIT_COMMIT` 未设置），Job 上下文也还没完全绑定（`JOB_NAME` 在部分场景为空）。

**解法**

| 场景 | 做法 |
|---|---|
| 需要 commit sha | 在 `sh` 里用 `TAG=$(git rev-parse --short HEAD)` |
| 需要分支名 | 用 `env.gitlabBranch`（GitLab 插件在 stage 内注入） |
| 需要 workspace 路径 | **写死**，或放在 `sh` 里用 `$PWD` 转换 |

`environment` 块只该放**常量**和**不依赖运行时上下文的值**。

**教训**

> **Pipeline 的求值顺序是「声明期 → 执行期」。** 依赖 checkout 结果的变量，必须在 stage 内部取，不能写在 `environment` 里。

---

## 坑 5 · GitLab 保存 webhook 时提示 `Invalid url given`

**现象**

Webhook URL 填的是内网地址 `http://10.0.1.11:8080/project/app`，GitLab 直接把保存按钮拦住，报 `Invalid url given`。

**根因**

GitLab 默认**禁止 webhook 访问内网地址**，防的是 SSRF 攻击 —— 攻击者如果能配置 webhook，就能让 GitLab 服务器去请求云厂商元数据接口（`169.254.169.254`）窃取凭证，或者扫内网管理端口。

**解法**

管理员账号登录 → **管理 → 设置 → 网络 → 出站请求** → 勾选：

> ☑ 允许来自 webhook 和集成的本地网络请求

保存后就能填内网地址了。

**这个开关是必需的，不是绕过** —— Jenkins 通过 GitLab API 回写 commit 状态、MR 评论，同样受这条限制。

**教训**

> 内网自建服务之间的调用，经常被厂商的安全默认值挡住。**报错信息往往只说「invalid」，不说「因为安全策略」**，这时候要想到去翻管理后台的「出站请求」类设置。

---

## 坑 6 · Jenkins 容器里 `docker` 和 `ssh` 都用不了

**现象**

两个报错，先后出现：

```
permission denied while trying to connect to the docker API at unix:///var/run/docker.sock
ssh: command not found
```

**根因**

| 问题 | 原因 |
|---|---|
| docker 权限 | `/var/run/docker.sock` 属主是 `root:docker`，容器内 Jenkins 用户（uid 1000）不在 docker 组 |
| 缺 docker 命令 | 官方镜像很瘦，不装 docker CLI |
| 缺 ssh | 同理，`openssh-client` 不一定带 |

**解法**

重建容器时补齐：

```bash
docker run -d --name jenkins \
  --group-add $(getent group docker | cut -d: -f3) \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v $(which docker):/usr/bin/docker \
  ... jenkins/jenkins:lts-jdk17
```

缺 ssh 时临时装（容器重建会丢，长期应做自定义镜像）：

```bash
docker exec -u root jenkins apt-get update
docker exec -u root jenkins apt-get install -y openssh-client
```

验收：

```bash
docker exec jenkins docker version   # 必须看到 Server 段，只有 Client 说明权限还没通
docker exec jenkins which ssh
```

**教训**

> **官方镜像「能启动」不等于「能干活」。** 挂 `docker.sock` 只解决了「能不能访问」，没解决「进程有没有权限访问」。

---

## 坑 7 · `docker run -v` 挂载的目录是空的

**现象**

```bash
docker run --rm -v /var/jenkins_home/workspace/app:/app -w /app node:22-alpine ls /app
```

容器内 `/app` 空无一物，而宿主机上那个目录明明有代码。

**根因**

**`-v` 的路径由 Docker daemon 解析，daemon 跑在宿主机上，看不到容器内的 `/var/jenkins_home`。**

Jenkins 容器里的 `/var/jenkins_home` 实际对应宿主机 `/srv/jenkins`，所以要传宿主机路径。

有意思的对比：`docker build .` 的 context 是**客户端**打包后发给 daemon 的，所以容器内路径能正常工作 —— 两个命令看着像，机制完全不同。

**解法**

在 Jenkinsfile 里做显式映射：

```groovy
environment {
  // 写死，不要用 ${env.JOB_NAME}（见坑 4）
  HOST_WORKSPACE = '/srv/jenkins/workspace/你的Job名'
}
```

```bash
docker run --rm -v "$HOST_WORKSPACE":/app -w /app node:22-alpine ...
```

**教训**

> **容器内的路径 ≠ 宿主机路径。** 凡是把路径交给 daemon 的场景（`-v`、`--mount`、`docker cp` 的宿主机侧），都要用宿主机视角。

---

## 坑 8 · 备份文件只有 20 字节，导入后表是空的

**现象**

```bash
gzip -dc backup.sql.gz | docker compose exec mysql mysql -uroot -p'xxx'
```

命令"成功"了，没有报错，但表是空的。

**根因**

`docker compose exec` **默认分配 TTY**。管道输入会被终端接管一部分，`mysql` 拿不到完整数据流。

**解法**

加 `-T`（禁用 TTY）：

```bash
gzip -dc backup.sql.gz | docker compose exec -T mysql mysql -uroot -p'xxx'
```

**同源问题**：管道里的 `gzip` 永远返回 0，即使 mysqldump 中途失败。所以必须验证内容，不能看退出码：

```bash
zcat backup.sql.gz | tail -3        # 必须看到 "-- Dump completed on ..."
```

**教训**

> **管道里任何一环失败，退出码可能都是 0。** 「命令没报错」不等于「事情做成了」，要有独立的验证手段（文件大小、尾部标记、行数比对）。

---

## 坑 9 · 推代码被拒：`! [rejected] ... (fetch first)`

**现象**

新建的 GitLab 项目，本地 push 报：

```
! [rejected]  main -> main (fetch first)
hint: Updates were rejected because the remote contains work that you do not have locally.
```

想 `--force` 覆盖，又报：

```
remote: GitLab: You are not allowed to force push code to a protected branch
```

**根因**

| 报错 | 原因 |
|---|---|
| `fetch first` | 建项目时勾了「用 README 初始化仓库」，远端先有一个提交 |
| `not allowed to force push` | `main` 默认是受保护分支，禁止强推 |

**解法**

正规做法是合并（保留两者的历史）：

```bash
git pull gitlab main --allow-unrelated-histories --no-rebase
# 如果 README.md 冲突，保留自己的：
git checkout --ours README.md && git add README.md
git commit --no-edit
git push gitlab 本地分支:main
```

> 建项目时**取消勾选** README 初始化，可以从源头避免这件事。

**教训**

> 受保护分支是**默认开启**的，这是好事 —— 它挡住了误操作。不要为了图快把它关掉，用合并解决一次就好。

---

## 坑 10 · 网页终端粘贴长脚本，文件被写坏

**现象**

用 `cat > deploy.sh <<'EOF' ... EOF` 粘贴 50 行脚本，执行后文件内容错乱：

```
chmod +x /opt/jiayu/deploy.sh 工介入" >&2 发布判定为失败）" >&2
-bash: /opt/jiayu/deploy.sh: No such file or directory
```

中文和命令混在一起，行都不完整。

**根因**

云控制台的网页终端（Workbench / VNC）对**粘贴长文本**有缓冲区限制，超过一定长度会被截断或错序。

**解法**

1. **分段写**：拆成 2–3 段，每段用 `cat >` / `cat >>`
2. **写完必验**：`bash -n script.sh`（只做语法检查，不执行）+ `wc -l` 核对行数
3. **更好的做法：脚本进 Git 仓库**，机器上 `git pull` 下来 —— 既避免粘贴问题，又有版本记录

**教训**

> **任何超过 20 行的内容，都不要靠终端粘贴传递。** 走 git、走文件上传，或者至少分段 + 校验。

---

## 坑 11 · 用 IP 访问 HTTPS，浏览器永远显示「不安全」

**现象**

配好证书后，`https://1.2.3.4` 能打开页面，但地址栏是红色警告，点开显示 `NET::ERR_CERT_COMMON_NAME_INVALID`。

**根因**

证书是签给**域名**的，SAN 列表里只有域名（可能含 `www.`），没有 IP。浏览器校验时发现「你访问的地址不在证书覆盖范围内」。

公信 CA **不给 IP 签证书**（除非付费的特殊场景）。

**解法**

把域名解析到服务器 IP，用域名访问：

```
DNS A 记录：app.example.com → 你的公网 IP
```

境外机器不需要 ICP 备案，加上就能用。

临时绕过（仅调试）：

```bash
curl -k https://1.2.3.4/...      # -k 跳过证书校验
```

**教训**

> **证书绑定的是「域名」，不是「机器」。** 换机器只要域名还指过去，证书就有效；换域名则必须重新签。

---

## 坑 12 · 备份和数据库在同一块盘上

**现象**

配好了每日 `mysqldump` + 保留 7 天，觉得「备份做完了」。

**根因**

备份文件存在 `/opt/app/backups/`，和 MySQL 的数据目录在**同一块云盘**上。这块盘坏了、或者实例被释放，数据和备份一起消失 —— 备份等于没有。

**解法**

至少做到「异地一份」：

| 方式 | 成本 | 自动化 |
|---|---|---|
| 每周手动 `scp` 到本地 | 0 | ❌ |
| `ossutil` / `rclone` 传对象存储 | 几块钱/月 | ✅ 可 cron |
| 传另一台服务器 | 0（已有机器） | ✅ 可 cron |

**教训**

> **备份的第一原则是「不在同一个故障域」。** 同盘 = 没备份，同机 = 几乎没备份，同可用区 = 只防了实例故障。

---

## 附：排查时最有用的五个判断

| 现象 | 含义 |
|---|---|
| `Connection refused` | 端口通，但没有服务在监听（**安全组已放行**） |
| `Connection timed out` | 包被丢弃（**安全组/防火墙拦了**，或 IP 根本不对） |
| 容器 `Exited (137)` | 被 SIGKILL，通常是 OOM |
| `vmstat` 的 `wa` > 30% | IO 瓶颈，不是 CPU 问题 |
| `free -h` 的 available < 200M | 内存告急，swap 会开始疯狂读写，进一步压垮 IO |

这几条能覆盖八成「服务连不上」的场景，比反复重启机器有效得多。
