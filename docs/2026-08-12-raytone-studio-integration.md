# Raytone Studio 接入 SaaS 国内测试与 UAT

本方案只新增 Raytone Studio 工作负载（后端 `raytone-studio-api`、前端 `raytone-studio-web`），
不修改 SaaS 平台业务服务。源码仓为 `raytone-lab/raytone-studio-backend` 与
`raytone-lab/raytone-studio-frontend`，各自的 `test` 分支发 nprod、`uat` 分支发上海 UAT；
运行配置拆为 `public-saas-test` 和 `public-saas-uat`。新旧服务并行，所有新 chart 默认
`enabled: false`，完成前置资源和验证后再切换对应环境的公网 `8081` 入口。

## 配置来源

| 配置 | `public-saas-test` | `public-saas-uat` |
|---|---|---|
| SaaS 环境 | `nprod-aws-beijing` | `uat-aliyun-shanghai` |
| Kubernetes namespace | `raytone-nprod` | `raytone-uat-aliyun-shanghai` |
| OIDC issuer | `http://43.196.147.233:8082/api` | `http://47.117.160.186:8082/api` |
| OIDC client ID | `codesphere`（当前共享测试 Client） | `codesphere`（当前共享测试 Client） |
| CodeSphere callback | `http://43.196.147.233:8081/oidc/callback` | `http://47.117.160.186:8081/oidc/callback` |
| Portal | `http://43.196.147.233:8082` | `http://47.117.160.186:8082` |
| Partner OpenAPI | `codesphere-ops-billing-openapi.raytone-nprod` | `codesphere-ops-billing-openapi.raytone-uat-aliyun-shanghai` |
| 模型 Gateway | `gateway.raytone-nprod/v1` | `gateway.raytone-uat-aliyun-shanghai/v1` |
| OIDC Client Secret | Broker 与产品两端的共享密钥（产品侧从 `raytone-studio-api-secret.SAAS_OIDC_CLIENT_SECRET` 注入） | Broker 与产品两端的共享密钥（产品侧从 `raytone-studio-api-secret.SAAS_OIDC_CLIENT_SECRET` 注入） |
| 对象存储 Secret | `codesphere-ops-user-api-s3` | `codesphere-ops-user-api-oss` |

不要使用旧 `codesphere-saas` 的 `GATEWAY_BASE_URL`。它指向 User API 兼容入口，不是本次
套餐模型调用使用的 Gateway。

## 平台前置操作

1. Admin 产品列表中创建或启用 CodeSphere 产品，`billingMode=SUBSCRIPTION`。
2. 配置免费/默认套餐，并为套餐配置启用状态的 `ModelAccess`；CodeSphere 模型列表以此为准。
3. 生成产品接入 token。Billing 只保存 SHA-256 hash，明文只在生成窗口展示一次。
4. 在各环境 SaaS User OIDC Broker 的回调白名单加入上表对应的 CodeSphere callback；产品不直连 Authing。

43 测试环境统一连接 SaaS User OIDC Broker，不再由 CodeSphere 直连底层 Authing。当前目标产品为
`Raytone Studio`（slug `raytone-studio`，Product ID
`1c866be1-38f8-477a-bae7-f5491f27d8b3`）；产品身份完全由 `SAAS_PRODUCT_TOKEN` 推导，产品后端
不传 `productId` 或 `productSlug`。

43 测试环境的非敏感 SaaS OIDC、产品接入和 AgentSphere 地址配置写在
`nprod-aws-beijing/raytone-studio-api/templates/configmap.yaml`。Client Secret、产品接入令牌、
凭据加密 key 和 AgentSphere Key 统一由 `raytone-studio-api-secret` 注入；ConfigMap 不保存明文凭据。
UAT 和生产沿用同一 Secret 契约，可切换到外部密钥管理系统而不改 Deployment。

Partner 开通请求为每个 CodeSphere 用户建立稳定个人租户：
`codesphere-personal-<local-user-id>`。订阅查询同时携带 `userId` 和该 `tenantId`。

## 独立运行资源

新后端不能直接复用旧 `codesphere-saas` 的数据库或 Redis DB。新主服务有独立 Alembic
schema、Redis Stream、事件投影和 daemon owner 状态，混用会导致迁移冲突或事件串流。

在 `raytone-nprod` 和 `raytone-uat-aliyun-shanghai` 分别预创建同名但内容独立的
`raytone-studio-api-secret`，必须包含：

> `raytone-nprod` 里早先按旧 chart 名建的是 `codesphere-public-saas-secret`。chart 改名后
> 必须先把它复制成 `raytone-studio-api-secret`（内容不变），否则开 `enabled=true` 时 pod 会
> 因 secretRef 不存在而起不来。库名 `codesphere_public_saas_v2` 与角色
> `codesphere_public_saas_user` 不随 chart 改名，保持原样。

| key | 要求 |
|---|---|
| `DATABASE_URL` | 独立数据库，asyncpg 可连接；例如独立 `codesphere_public_saas` 库 |
| `REDIS_URL` | 独立 Redis DB 或独立实例，不与旧 SaaS 共用 DB 0 |
| `SECRET_KEY` | CodeSphere 自签 JWT 随机密钥 |
| `MAINTENANCE_ADMIN_TOKEN` | 独立随机管理 token |
| `SAAS_OIDC_CLIENT_SECRET` | OIDC Client Secret；nprod/UAT 均从 Secret 注入 |
| `SAAS_PRODUCT_TOKEN` | Billing Partner 产品接入 token |
| `SAAS_CREDENTIAL_ENCRYPTION_KEY` | CodeSphere 自有 Fernet key |
| `AGENTSPHERE_KEY` | AgentSphere 环境专属 key；nprod 当前复用 private-test key |
| `SANDBOX_PREVIEW_TICKET_SECRET` | 43 后端与 223 OpenResty 共用的独立预览票据 key，至少 32 字节 |

各环境的 `SAAS_PRODUCT_TOKEN` 和 `SAAS_CREDENTIAL_ENCRYPTION_KEY` 均由 Secret 注入。
Fernet key 可在后端仓使用以下命令生成：

```bash
uv run python -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())'
```

## 镜像与启用

后端运行时由 `ENVIRONMENT` 选择对应配置；前端必须为目标环境指定构建模式：

```bash
docker build -t <backend-image> .
docker build --build-arg BUILD_MODE=public-saas-test -t <test-frontend-image> .
docker build --build-arg BUILD_MODE=public-saas-uat -t <uat-frontend-image> .
```

两个环境都由各自的 build-box 构建，不使用 GitHub Actions（Actions 只跑 CI）：

| 环境 | build-box | 命令 |
|---|---|---|
| nprod 北京（`test` 分支） | `03-nprod-aws-beijing` | push 到 `test` 由 org webhook 自动触发 `build-push-nprod-aws-beijing.sh --deploy nprod raytone-studio-api\|raytone-studio-web` |
| 上海 UAT（`uat` 分支） | `05-uat-aliyun-shanghai` | 手动 `./build-push-uat-aliyun-sh.sh --deploy raytone-studio-api raytone-studio-web`；**首次须带 `ACR_ENSURE_REPO=1`**（ACR 里这两个 repo 还不存在） |

两边都会推镜像、回写下面对应的 values.yaml 并 push GitOps。

测试环境镜像 tag 写入：

- `nprod-aws-beijing/raytone-studio-api/values.yaml`
- `nprod-aws-beijing/raytone-studio-web/values.yaml`

UAT 环境镜像 tag 写入：

- `uat-aliyun-shanghai/raytone-studio-api/values.yaml`
- `uat-aliyun-shanghai/raytone-studio-web/values.yaml`

叶 chart 自身默认 `enabled: false`，用于防止手工误部署；App-of-Apps 已为 child Application
透传 `enabled=true`。资源准备完成后，在对应环境的
`aws-eks-workload-apps/<environment>/apps/values/raytone.yaml` 将后端和前端 child Application
的 `enabled` 成对改为 `true`。先同步工作负载，但暂不修改公网 L4 映射。

## 验证与切流

1. 确认 migration Job 成功，后端 `/health/live` 与 `/health/ready` 都返回 200。
2. 在集群内访问新前端 `/healthz`，并验证 `/api/auth/oidc/login` 返回 SaaS User Broker 授权地址。
3. 使用测试账号完成 OIDC 回调、首次产品开通、套餐与模型列表同步。
4. 发起一次真实模型请求，确认调用 `gateway.../v1`，并在 Billing 中产生正确产品用量。
5. 将目标环境公网 `:8081` 的 L4 后端从旧前端 Service 切到
   `raytone-studio-web:80`；测试为 `43.196.147.233`，UAT 为 `47.117.160.186`。
6. 验证登录、刷新、Portal 跳转、SSE、多轮对话、文件上传和凭据轮换后，再下线旧工作负载。

回滚只需把 `8081` L4 后端切回旧 `codesphere-frontend-saas:80`；不要回滚或删除已经写入的
新数据库和 Redis 状态。
