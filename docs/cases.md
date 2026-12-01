# 三个真实排查案例

> **用法**：这三个案例不是为了背答案，是为了在被问到「你遇到过什么问题、怎么解决的」时，**有具体的、可追问的故事**。
>
> 每个案例都按「现象 → 排查 → 根因 → 解法 → 取舍 → 可能被追问」写。面试时讲到「取舍」就够了，前四段是给自己垫底的。
>
> 三个案例的共同点是：**报错信息都在误导你**。这也是它们值得讲的原因 —— 能定位到根因，比会敲命令值钱。

---

## 案例一：Jenkins 容器起不来，因为它写不了自己的家目录

### 现象

`docker run` 之后容器反复重启，`docker logs` 里能看到启动失败，但错误信息指向的是 Jenkins 内部初始化，看不出是权限问题。

### 排查

```bash
docker logs jenkins --tail=40
docker inspect jenkins --format '{{.State.Status}} {{.State.ExitCode}}'
```

关键不是看报错文本，而是看**容器为什么退**：Jenkins 启动时要往 `/var/jenkins_home` 写一堆初始化文件，写不进去就直接退。

### 根因

Jenkins 官方镜像内部的运行用户是 `jenkins`，**UID/GID 固定为 1000**。而宿主机上 `mkdir` 出来的 `/srv/jenkins` 属主是 `root:root`（UID 0）。

把宿主目录挂进容器后，容器内的 UID 1000 对这个目录**没有写权限**。

### 解法

```bash
mkdir -p /srv/jenkins && chown 1000:1000 /srv/jenkins
```

这里有个细节值得说：**用 UID 数字，不用用户名**。宿主机上没有 `jenkins` 这个用户，你在宿主机执行 `chown jenkins:jenkins` 会直接失败。跨容器边界时，**UID 才是唯一可靠的身份**，用户名只在各自的 `/etc/passwd` 里有意义。

### 取舍

另一种写法是让容器以 root 跑（`--user root`），权限问题立刻消失。但没有采用，因为：

- 这会掩盖真实问题 —— 下次换台机器、换个挂载目录，同样的坑会重来
- 后面还要挂 `docker.sock`，本来就该最小化权限而不是最大化

### 可能被追问

| 问题 | 答法 |
|---|---|
| 为什么不直接把宿主目录 `chmod 777`？ | 等于把凭据目录向所有用户开放。Jenkins 家目录里存着凭据私钥 |
| 怎么确认是权限而不是路径写错？ | 用 `docker run --rm -v /srv/jenkins:/x alpine touch /x/probe` 单独验证挂载点可写，把「挂载」和「应用」两个变量拆开 |

---

## 案例二：容器里能执行 `docker`，但连不上 daemon

### 现象

Jenkins 里配好流水线，第一件事就是想 `docker build`，结果报：

```
permission denied while trying to connect to the docker API
at unix:///var/run/docker.sock
```

### 排查

先跑 `docker exec jenkins docker version`，看到的是**只有 Client、没有 Server**：

```
Client: Docker Engine - Community
 Version: 29.10.1
 ...
permission denied while trying to connect to the docker API ...
```

这一步是整个排查的分水岭 —— **有 Client 说明二进制在，缺 Server 说明连不上守护进程**。如果是 `command not found`，那是另一个问题（二进制没挂进来），解法完全不同。

再确认权限边界：

```bash
getent group docker          # → docker:x:984:
ls -l /var/run/docker.sock   # → srw-rw---- 1 root docker
```

两行合起来说明：socket 只允许 `root` 和 `docker` 组读写，而 `docker` 组的 **GID 是 984**。容器内的 jenkins 用户（UID 1000）不在这个组里。

### 根因

`socket` 的权限校验走的是 **GID**，而容器内的用户组和宿主机的组是两套独立的命名空间 —— 容器里根本没有 GID 984 这个组。

### 解法

重建容器，把宿主机 docker 组的 GID 作为**附加组**加进去：

```bash
docker rm -f jenkins
docker run -d --name jenkins -p 8080:8080 -p 50000:50000 --restart always \
  --group-add $(getent group docker | cut -d: -f3) \
  -v /srv/jenkins:/var/jenkins_home \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v $(which docker):/usr/bin/docker \
  jenkins/jenkins:lts-jdk17
```

拆开看四个关键点：

| 参数 | 作用 | 不加会怎样 |
|---|---|---|
| `--group-add $(getent group docker \| cut -d: -f3)` | 把宿主 docker 组的 GID 加进容器 | `permission denied`，就是本次的报错 |
| `-v /var/run/docker.sock:...` | 让容器能操作**宿主**的 Docker（Docker outside of Docker） | 容器里没有 daemon 可连 |
| `-v $(which docker):/usr/bin/docker` | 把宿主机的 docker 命令行工具挂进容器 | `docker: command not found` |
| `--restart always` | 开机自动起 | 重启后流水线静默失效 |

**`docker rm -f` 不会丢数据** —— 因为 `/srv/jenkins` 是挂载出来的，配置、凭据、构建历史都在宿主机上。这一点值得单独说：容器是"可弃的"，状态在卷里。

### 取舍

`--user root` 也能解决，而且一行搞定。没有采用，因为挂了 `docker.sock` 之后，容器内的进程本来就已经等价于宿主 root 权限 —— 既然如此，更应该用**显式的、最小化的**方式授予（加一个组），而不是把所有权限一把给全。安全上两者等价，可读性上差很多：`--group-add` 能让人一眼看出"它需要 docker 权限"，`--user root` 看不出需求是什么。

### 可能被追问

| 问题 | 答法 |
|---|---|
| 为什么不用 Docker-in-Docker（DinD）？ | DinD 要 `--privileged`，等于把整个宿主交给容器，且构建层缓存无法复用。挂 socket 是更常见的做法，代价是容器获得了宿主 Docker 的完整控制权 —— 所以 Jenkins 本身必须可信 |
| 这样安全吗？ | 不安全，等价于给容器 root。生产里会用 rootless Docker、Kaniko 或在独立构建节点上跑，避免 CI 容器直接碰生产宿主 |
| GID 换个机器就变了怎么办？ | 所以用 `$(getent group docker \| cut -d: -f3)` 动态取，而不是写死 984。写死的话换台机器就 100% 失败 |

---

## 案例三：Webhook 返回 401 —— 不是网络问题

### 现象

GitLab 配置 webhook 指向 Jenkins，点「测试 → 推送事件」，返回：

```
HTTP ERROR 401
Invalid token
URI: /project/test-clone
```

### 排查

**第一步：先分清 401 和超时的区别。**

| 状态码 | 含义 | 排查方向 |
|---|---|---|
| 超时 / `000` | 包没到，或端口没开 | 安全组、内网路由、服务是否在跑 |
| **`401`** | **请求到了，认证没过** | 凭据、token、认证配置 |
| `404` | 到了，但路径不对 | Job 名拼错 |

**能拿到 401，说明网络是通的** —— 这一步就能省掉一半无效排查。很多人看到 webhook 失败第一反应是查防火墙，方向就错了。

**第二步：对齐两边的 Secret token。**

Jenkins 侧的 token 藏在两层折叠里：

```
Job → 配置 → 构建触发器 → 勾选 GitLab 那项 → 点右边「高级」展开 → Secret token
```

GitLab 侧在：`Webhook 列表 → 编辑 → Secret token`。

两边逐字符比对（注意首尾空格）。

### 根因

两边 token 不一致。而且这里有个容易踩的坑：**token 可能不是 Job 级的**。新版 GitLab 插件允许在「系统管理 → 系统 → GitLab」里配**全局** Secret token，全局配置会覆盖 Job 级的。如果只改了 Job 里的，GitLab 那边填的却是全局的，照样 401。

还有一个更隐蔽的原因：如果 Jenkins 的 GitLab 配置里勾了 **`Enable authentication for '/project' end-point`**，那么这个端点会要求 Jenkins 自己的登录态 —— 而 GitLab 发 webhook 时只会带 Secret token，不带 Jenkins 认证，必然被拒。

### 解法

**以 Jenkins 为准，单向对齐**，不要试图猜哪边是对的：

1. Jenkins 里点 `Generate` 重新生成一串
2. 复制
3. GitLab 里把 Secret token **整栏清空**再粘贴（不清空直接粘容易粘成两串）
4. 保存
5. 用「测试 → 推送事件」重试

同时确认 `Enable authentication for '/project' end-point` 是**取消勾选**状态。

### 验证（两边都要看）

| 侧 | 成功的标志 |
|---|---|
| GitLab | `Hook executed successfully: HTTP 200` |
| Jenkins | 构建历史里出现 `Started by GitLab push by <用户名>` |

**只看 GitLab 返回 200 不够** —— 那只证明 Jenkins 收到了请求，不证明它真的触发了构建。反过来，只看 Jenkins 有构建也不够，可能是别的 webhook 触发的。两边对上才算通。

### 取舍

为什么用 Secret token 而不是在 URL 里带用户名密码？

看到过把凭据写进 URL 的配置，形如 `http://user:pass@host:8080/project/job?token=xxx`。问题是：**URL 会进日志、进浏览器历史、进 GitLab 的事件记录**，等于凭据明文散落多处。Secret token 走请求头，不进 URL，泄露面小得多。

### 可能被追问

| 问题 | 答法 |
|---|---|
| Secret token 能防止什么？ | 防止任意人构造 POST 打到 Jenkins 触发构建（否则 Jenkins 的 `/project/xxx` 就是个公开的构建触发器）。它不加密内容，只做来源校验 |
| 为什么不直接用 Jenkins 的 API Token？ | 那是反向的 —— Jenkins API Token 是"人访问 Jenkins"用；webhook 是"GitLab 访问 Jenkins"，走的是同一个端点，但需要的是共享密钥而不是用户身份 |
| 401 和 403 的区别？ | 401 是"你没证明你是谁"，403 是"知道你是谁但你没权限"。配置问题里两者都常见，401 优先查凭据，403 优先查权限 |

---

## 三个案例的共同点（面试收尾可以这么说）

> 「这三个问题有个共同特征：**报错信息指向的地方，都不是真正的原因。**
>
> 第一个是容器退，看起来像应用启动失败，实际是文件权限；第二个是权限报错，但真正的边界在 GID 命名空间；第三个是 401，看起来像网络或配置，实际是两边 token 没对齐。
>
> 我后来养成一个习惯：**先判断错误属于哪一类**（是没连上、连上了没权限、还是连上了权限也够但逻辑错了），再决定查什么。这个分类比记住具体命令有用得多。」

这个收尾比列清单有价值，因为它说明的是**方法论**，不是经验条目。
