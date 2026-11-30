/**
 * 通用 CI/CD 流水线模板
 *
 * 五个阶段：Test → Build → Push → Deploy → Verify
 * 配套：deploy.sh（带回滚）、scripts/notify.sh（钉钉通知）
 *
 * ────────────────────────────────────────────────────────────
 * 使用方法：
 *   1. 改下面 environment 块里的 5 个值
 *   2. Jenkins 新建 Pipeline Job → Pipeline script from SCM → 指向本仓库
 *   3. 分支说明符填 */main（不是 */master）
 *   4. 脚本路径填 Jenkinsfile
 *
 * 依赖的 Jenkins 凭据（系统管理 → 凭据）：
 *   gitlab-token       用户名 + 访问令牌     拉代码
 *   deploy-ssh-key     SSH 用户名 + 私钥     部署到目标机
 *   dingtalk-webhook   保密文本              钉钉机器人 webhook（可选）
 * ────────────────────────────────────────────────────────────
 */

pipeline {
  agent any

  options {
    // 只保留最近 20 次构建，防止 workspace 和归档撑满磁盘
    buildDiscarder(logRotator(numToKeepStr: '20'))
    timestamps()
    timeout(time: 20, unit: 'MINUTES')

    // 禁止并发构建。必须加，原因见 docs/pitfalls.md 坑 3：
    // 一次 MR 合并会同时触发 push 和 MR 两个 webhook，
    // 两个构建抢同一个 workspace，后到的撞 index.lock 直接失败。
    disableConcurrentBuilds()
  }

  /* ═══════════ 需要改成你的环境（5 处）═══════════ */
  environment {
    // 镜像仓库地址（registry:2 或 Harbor，内网地址）
    REGISTRY = 'registry.example.com:5000'

    // 仓库路径，不含 registry 前缀
    REPO = 'group/app'

    // 部署目标机的内网 IP（走内网，不占公网带宽）
    BUSINESS_HOST = '10.0.1.12'

    // 对外访问地址，用于最后一步打健康检查
    PUBLIC_URL = 'https://app.example.com'

    // Jenkins workspace 在【宿主机】上的真实路径。
    //
    // 为什么必须写死宿主机路径：docker run -v 由 daemon 解析，
    // 而 daemon 看不到容器内的 /var/jenkins_home。
    // 为什么不用 ${env.JOB_NAME}：Declarative 的 environment 块在
    // Job 名绑定到 env 之前就求值，会展开成空串（见 pitfalls 坑 4）。
    // 代价：Job 改名后要同步改这一行。
    HOST_WORKSPACE = '/srv/jenkins/workspace/YOUR_JOB_NAME'
  }

  stages {

    /**
     * 分支守卫
     *
     * 为什么需要：GitLab 的 Push Events 默认监听【所有分支】，
     * 推功能分支也会触发构建，但 Job 的 branch specifier 是 */main，
     * 于是构建的是 main 的代码 —— 白跑一次。
     *
     * 备选方案是在 Jenkins 触发器里用 "Filter branches by name"，
     * 但部分插件版本保存时报错（见 pitfalls 坑 12），所以用代码兜底。
     */
    stage('Guard') {
      steps {
        script {
          def branch = env.gitlabBranch ?: ''
          if (branch && branch != 'main') {
            echo "分支 ${branch} 不是主干，跳过构建与部署"
            currentBuild.result = 'ABORTED'
            error("非主干分支，不执行")
          }
        }
      }
    }

    stage('Test') {
      steps {
        sh '''
          set -e
          echo "→ 在独立 node 容器里跑测试（不污染 Jenkins 环境）"
          docker run --rm \
            -v "$HOST_WORKSPACE":/app \
            -w /app \
            node:22-alpine \
            sh -c "npm ci --no-audit --no-fund && npm test"
        '''
      }
    }

    stage('Build') {
      steps {
        sh '''
          set -e
          # tag 用 commit sha，不用 latest。
          # latest 一覆盖，回滚就失去参照物（见 pitfalls 坑 3 的延伸）
          TAG=$(git rev-parse --short HEAD)
          echo "→ 构建 $REGISTRY/$REPO:$TAG"
          docker build -t "$REGISTRY/$REPO:$TAG" .
          echo "$TAG" > .build-tag
        '''
      }
    }

    stage('Push') {
      steps {
        sh '''
          set -e
          TAG=$(cat .build-tag)
          echo "→ 推送 $REGISTRY/$REPO:$TAG"
          docker push "$REGISTRY/$REPO:$TAG"
        '''
      }
    }

    /**
     * 部署
     *
     * 动作全部在目标机的 deploy.sh 里，这里只负责「传参 + 触发」。
     * 好处：部署逻辑可以用 bash 调试，不用改 Jenkinsfile 重跑流水线。
     */
    stage('Deploy') {
      steps {
        withCredentials([sshUserPrivateKey(
            credentialsId: 'deploy-ssh-key',
            keyFileVariable: 'SSH_KEY')]) {
          sh '''
            set -e
            TAG=$(cat .build-tag)
            chmod 600 "$SSH_KEY"
            ssh -i "$SSH_KEY" \
                -o StrictHostKeyChecking=no \
                -o UserKnownHostsFile=/dev/null \
                root@"$BUSINESS_HOST" \
                "/opt/app/deploy.sh $REGISTRY/$REPO:$TAG"
          '''
        }
      }
    }

    stage('Verify') {
      steps {
        sh '''
          TAG=$(cat .build-tag)
          echo "→ 仓库中的 tag："
          curl -s "http://$REGISTRY/v2/$REPO/tags/list"
          echo ""
          echo "→ 线上健康检查（走真实域名，验证用户访问路径）："
          curl -sk -o /dev/null -w "HTTP %{http_code}\\n" "$PUBLIC_URL"
        '''
      }
    }
  }

  post {
    success {
      script {
        withCredentials([string(credentialsId: 'dingtalk-webhook', variable: 'DING_URL')]) {
          sh """
            chmod +x scripts/notify.sh || true
            ./scripts/notify.sh '成功' '${env.gitlabBranch ?: 'main'}' '${env.GIT_COMMIT?.take(7)}' '${(currentBuild.duration / 1000).round()}s' '${env.BUILD_URL}'
          """
        }
      }
    }

    failure {
      script {
        withCredentials([string(credentialsId: 'dingtalk-webhook', variable: 'DING_URL')]) {
          sh """
            chmod +x scripts/notify.sh || true
            ./scripts/notify.sh '失败' '${env.gitlabBranch ?: 'main'}' '${env.GIT_COMMIT?.take(7)}' '${(currentBuild.duration / 1000).round()}s' '${env.BUILD_URL}'
          """
        }
      }
    }
  }
}
