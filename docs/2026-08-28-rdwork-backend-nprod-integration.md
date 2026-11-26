# rdwork-backend 接入 nprod 北京 —— 资源清单

源码仓 `raytone-lab/rdwork-backend`（package `rdwork-backend-cloud`，Node 22 + TypeScript +
drizzle）。现状只在 207（`10.10.206.207`）以 systemd 承载，本文列出搬进 nprod EKS
（`raytone-nprod` / cn-north-1）所需的全部资源，以及三个尚未解决的阻塞项。

本文只写清单与判据。仓内纪律见该仓 `deploy.md`（唯一入口）、`CONVENTIONS.md §8`、
`deploy/DOCKER.md`（容器承载）。**字段基线不要取 `.env.example`** —— 见文末「文档陷阱」。

---

## 1. 要部署几个：2 个 Deployment + 1 个 Job，来自 2 个镜像

一个代码库、两个进程入口，**照抄一面给另一面就会坏**（下表后两行是踩点）。

| # | 工作负载 | 入口 | 端口 env | 探活 | 优雅停止 | 镜像 |
|---|---|---|---|---|---|---|
| 1 | 主面 | `node dist/server.js`（Dockerfile 默认 CMD） | `PORT` | `/v1/healthz`、`/v1/readyz` | 15s | `runtime` |
| 2 | 转发面 `/gw/v1` | `node dist/gateway-server.js`（覆盖 command） | `GATEWAY_PORT` | **`/healthz`（无 `/v1`）** | **90s** | 同一个 `runtime` |
| 3 | 迁移 Job | `pnpm db:migrate` | — | — | — | **`--target migrate`** |

- 第 3 个**必须单独出镜像**：`runtime` 只装生产依赖，而 `drizzle-kit` 是 devDependency。
- `CMD` 不能走 `pnpm start`：两个入口各自 `process.on('SIGTERM')`，pnpm 当 PID 1 不转发信号。
- 另有一次性入口 `dist/bootstrap-admin.js`（`identity:bootstrap`），按需当 Job，非常驻。
- **管理台前端不在镜像里**：`ADMIN_WEB_ROOT` 指向仓外产物。不配 = 不挂 `/admin/`，服务照常起；
  **配了但目录/`index.html` 不存在 = 拒绝启动**。k8s 里要么不配，要么 volume 挂进去。

## 0. 已就位 / 仍缺（2026-09-03）

已就位：

- **库** `rdwork_cloud_v2` + 属主角色 `rdwork_cloud_user`（最小权限，实连验证过 SSL 与建表权限，空库）
- **Secret** `rdwork-api-secret`，目前**只有** `DATABASE_URL`（含 `?sslmode=require`）
- **ECR** `raytone-rdwork-backend` 与 `raytone-rdwork-backend-migrate`（由 build-box `ensure_repo` 自动创建）
- **镜像** 首次构建已推：两个仓同为 `nprod-e89555a-20260828-1428`（tag 已 `batch-get-image` 验证可解析）
- **chart** `nprod-aws-beijing/rdwork-api` + `rdwork-gateway`，app-of-apps 两个条目，均 `enabled: false`（2026-10-15 下线，2026-10-20 chart 与条目已删除，见 git 历史）
- **build-box** target `rdwork-backend` / `rdwork-backend-migrate` 已接线并同步到 box，webhook 白名单已加

仍缺（开 `enabled=true` 之前必须解决）：

1. Secret 里 SaaS 段凭据（`SAAS_PRODUCT_TOKEN` + `SAAS_CREDENTIAL_ENCRYPTION_KEY`）—— 四样同时在或同时缺，缺则拒绝启动
3. §7 的三个阻塞项：老 Python 后端、AgentMatrix、chart 切法确认

OIDC 的五样配置与两层回调白名单已经按 8089 端口写入 nprod chart；上线前仍需按 §9 完成
Secret、Pod 环境变量和真实 OIDC 流程验收。

## 2. 数据库：需要，且必须在 nprod 新建

| 项 | 值 |
|---|---|
| 实例 | `raytonelab-nprod-postgres.cbkqyakowgqn.rds.cn-north-1.amazonaws.com.cn:5432` |
| 库名 | **`rdwork_cloud_v2`** |
| 属主角色 | **`rdwork_cloud_user`** |
| 迁移 | drizzle，**20 个** `db/migrations/*.sql`；账本表 `drizzle.__drizzle_migrations` |

**为什么带 `_v2`**：该实例 21 个库中 8 个带 `_v2`，owner 均为 `<base>_user`；**不带 `_v2` 的全部
owner=`raytone`，那些是 v1 遗留库**。所以在这个实例里，缺 `_v2` 表达的是「旧的」——
叫 `rdwork_cloud` 会和 `tokenplatform` / `ruidong_billing` 那批遗留库混为一类。角色名按约定
不带 `_v2`（对照 `codesphere_public_saas_v2` → `codesphere_public_saas_user`）。

建库需 `createdb` 权限，实例上只有 `raytone`（createdb+createrole）与 `rdsadmin`（superuser）具备；
各服务的 `*_user` 角色一律无建库权。

```sql
-- 用 raytone 或 rdsadmin 执行
CREATE ROLE rdwork_cloud_user LOGIN PASSWORD '<强随机>';
CREATE DATABASE rdwork_cloud_v2 OWNER rdwork_cloud_user;
```

DB 未配也能启动，但 `/v1/readyz` 显式 degraded（不是静默）。

## 3. 不需要的依赖

**Redis、Kafka、对象存储、消息队列一个都不用**（23 个在用字段里零引用）。这与平台其它服务
不同，别照抄别人的 chart 带上 Redis/Kafka Secret。

## 4. 外部依赖与 nprod 实测可达性

从 `raytone-nprod` 集群内 pod 实测：

| 依赖 | 207 现值 | nprod | 处理 |
|---|---|---|---|
| 平台 Partner OpenAPI | `http://43.196.147.233:8087/partner/v1` | ✓ | 改走集群内 `codesphere-ops-billing-openapi.raytone-nprod.svc.cluster.local` |
| 平台 OIDC Broker | `http://43.196.147.233:8082/api` | ✓ | issuer 必须与公网 discovery 返回值完全一致，**不能**改成 ClusterIP |
| 平台 LLM Gateway | `http://43.196.147.233:8085` | ✓ | 可走 `gateway.raytone-nprod...`；★ **不含 `/v1`**，见 §6 |
| SkillPlaza | `https://test.iruidong.com/plaza` | ✓ 通 | 无需处理 |
| AgentMatrix | `https://api.agentmatrix.pro` | ✗ **timeout** | 阻塞，见 §7 |
| 老 Python 后端 | `http://127.0.0.1:30082`（`LEGACY_AUTH_BASE_URL`） | ✗ **timeout** | 阻塞，见 §7 |

## 5. 配置与凭据

### 5.1 进 Secret（8 个，绝不进 ConfigMap）

`DATABASE_URL`、`AGENTMATRIX_API_KEY`、`INTERNAL_API_TOKEN`、`SKILLPLAZA_PARTNER_KEY`、
`SAAS_PRODUCT_TOKEN`、`SAAS_CREDENTIAL_ENCRYPTION_KEY`、`SAAS_OIDC_CLIENT_SECRET`、
`SAAS_OIDC_SEAL_KEY`

★★ 其中两个**跨产品共用，重签会连坐且失效是静默的**：`SAAS_PRODUCT_TOKEN` 与
`SAAS_OIDC_CLIENT_SECRET` 与 Raytone Studio 用的是同一个产品（`SAAS_PRODUCT_SLUG=raytone-studio`）
和同一个 OIDC client。2026-08-27 在 Admin 重签该产品 token 后，207 上 rdwork test 立即
401（实测与不带 token 同响应），而应用侧只在真正调用时才抛错 —— pod 正常起、探针全绿。
**任何一次重签都必须同步所有消费方。**

★ `SAAS_CREDENTIAL_ENCRYPTION_KEY` 是不可逆红线：库里虚拟 Key 是密文，平台侧明文只在
provision/rotate 那一刻交付、无查询端点可取回。搬库必须配同一把 key；换了 key 密文即成垃圾，
只能 rotate，而 rotate 会连坐多产品。新库为空则不适用 —— 但一旦写入就锁死。

### 5.2 进 ConfigMap

`NODE_ENV`（nprod 取 **`test`**）、`HOST`、`PORT`、`GATEWAY_PORT`、`LOG_LEVEL`、
`AGENTMATRIX_BASE_URL`、`AGENTMATRIX_API_KEY_EXPIRES_AT`、`LEGACY_AUTH_BASE_URL`、
`SKILLPLAZA_BASE_URL`、`SAAS_PARTNER_API_URL`、`SAAS_PRODUCT_SLUG`、`SAAS_OIDC_ISSUER`、
`SAAS_OIDC_CLIENT_ID`、`SAAS_OIDC_REDIRECT_URI`、`SAAS_OIDC_ALLOW_INSECURE_HTTP`、
`SAAS_GATEWAY_BASE_URL`、（可选）`ADMIN_WEB_ROOT`

★ **代码里没有 `nprod` 这个 `NODE_ENV` 值**：合法值只有 `test` | `prod` | `dev`，填别的
退出码 1 拒绝启动。nprod 属于测试层级，填 `test`。环境标识要进日志就用一个不参与逻辑分支的
独立标签字段。

### 5.3 平台侧登记

- **OIDC 回调两层白名单，缺一层就不通**：Broker 侧 `codesphere-ops-user-api` 的
  `SAAS_SSO_REDIRECT_URIS`，以及本服务自己的 `SAAS_OIDC_REDIRECT_URI`。
  ★ `local` provider 登录**不受影响**，所以「我能登进去」推不出「用户能登进去」——
  判 SaaS 登录是否通**必须走 OIDC**。
- 产品 token 由 Admin 产品列表签发（Billing 只存 SHA-256 hash，明文只展示一次）。

## 6. 镜像与构建（build-box `03-nprod-aws-beijing`）

| 项 | 值 |
|---|---|
| ECR 仓 | `raytone-rdwork-backend`（runtime，两面共用）、`raytone-rdwork-backend-migrate` |
| 源分支 | `test`（nprod 约定） |
| BuildKit | ★ **本 Dockerfile 强依赖**（`# syntax=`、`--mount=type=cache`、heredoc 三样）。build-box 已具备：buildx 0.30.1 / docker 29.1.3 |
| tag | `nprod-<sha7>-<ts>`；**禁 `latest`** |

两处需改 build-push 脚本：

1. **`--target migrate`**：迁移镜像靠它切 stage。脚本的 `BUILD_ARGS` 字段是原样展开进
   `docker build` 的，把 `--target migrate` 写进该字段即可，无需改脚本结构。
2. **`GIT_SHA` 传参**：脚本对所有 target 统一传的是 `--build-arg BUILD_SHA`，而本仓
   Dockerfile 声明的是 `ARG GIT_SHA`。不传则 `dist/.buildstamp` 的 `head` 保持 `null`
   （如实，不致命，但丢了溯源）。建议在脚本里与 `BUILD_SHA` 并列再传一份 `GIT_SHA`。

★ 容器里没有 `.git`，`scripts/gate-dist-fresh.mjs` 那道血缘闸只会打印「无法判定」后放行 ——
**它在容器里等于失效**。「跑的是哪份代码」由不可变 tag + `GIT_SHA` 写进 buildstamp + registry
摘要三样承担。

## 7. ★★★ 三个阻塞项（写 chart 之前必须定）

### 7.1 老 Python 后端是硬依赖，nprod 里不存在

207 上跑着 5 个 rdwork systemd 单元，**只有 3 个属于本仓**（`*-cloud-*`）。`:30081` / `:30082`
是 **gunicorn（Python）**、另一个代码库的老后端。本仓通过 `LEGACY_AUTH_BASE_URL=http://127.0.0.1:30082`
依赖它，靠的是「同机 localhost」，搬到 k8s 即断，且 nprod 连不到 207。

⟹ 三条路：把老后端一并搬进 nprod / 打通网络 / 确认该依赖在 nprod 场景可不配。**未定。**

### 7.2 AgentMatrix 从 nprod 出不去

`api.agentmatrix.pro:443` 实测 timeout（同 pod 到 `test.iruidong.com:443` 正常，说明出网本身没问题）。
且该段是「整段可缺 = 功能未启用；**配一缺一 = 拒绝启动**」。

⟹ 要么整段不配（功能关闭），要么解决出网。另注：`AGENTMATRIX_API_KEY` 在 207 的 test 与 prod
是**同一把**，而配额 20/tenant，再加一个环境会三方互相收掉对方的活档案。**未定。**

### 7.3 chart 怎么切

本仓既有先例：`codesphere-billing` 一个源码仓出 `codesphere-ops-billing-api` +
`codesphere-ops-billing-openapi` **两个 chart**，且 openapi 的 `envFrom` 直接引用
**billing-api 的 ConfigMap**（跨 chart 共享 ConfigMap 是本仓既成做法，非禁忌）。

⟹ 建议同形：`rdwork-api`（主面 + migrate Job + ConfigMap + Secret 引用）与
`rdwork-gateway`（转发面，复用 `rdwork-api-config`）。**待确认。**

★ 若两面分成两个 Application，注意**跨 Application 没有 sync-wave 顺序保证** —— 开启顺序应
先主面（Service + ConfigMap 就位）再转发面，与 Raytone Studio 前后端同理。

## 8. 对外暴露（如需公网）

nprod 公网入口是 `ingress-nginx-public-controller`（NLB `43.196.147.233`），端口映射在
**手工维护**的 `ingress-nginx/tcp-services` ConfigMap，且 controller Service 也要同步加端口。
两者都**不在 GitOps 里**，`helm upgrade` 会丢掉手工加的端口。

现有占用：8081（指向已停服的 `codesphere-frontend-saas`，**死映射**）、8082 user-web、
8083 admin-web、8084 argocd、8085 gateway、8086 landing、8087 billing-openapi、
8088 raytone-studio-web、8089 rdwork-api、8090 rdwork-gateway、8091 skill-plaza。

## 9. 判据：怎么算部署成功

`systemctl is-active` / `pod Running` **都不是判据**。至少：

```bash
curl -sS http://<主面>/v1/healthz                 # 200
curl -sS http://<主面>/v1/readyz                  # 200 且 {"status":"ready","checks":[{"name":"database","status":"up"}]}
curl -sS http://<转发面>/healthz                   # 200 —— 注意无 /v1
curl -o /dev/null -w '%{http_code}' http://<主面>/v1/auth/me                    # 401
curl -o /dev/null -w '%{http_code}' http://<主面>/v1/definitely-not-a-route      # 404 ← 对照组
```

最后一条是对照组：只看 401 分不出「认证闸在工作」与「路径根本不存在」。

其余两条：迁移账本条数 == `db/migrations/*.sql` 个数；以及**从客户端真走一次 OIDC 登录 +
真发一条经 `/gw/v1` 的消息**。

## 10. 文档陷阱：`.env.example` 不是完整字段清单

该仓 `deploy.md` 称字段清单以 `.env.example` 为准，但 207 实际在用 23 个字段，其中
**12 个 `.env.example` 里没有**：

```
ADMIN_WEB_ROOT              AGENTMATRIX_API_KEY_EXPIRES_AT   INTERNAL_API_TOKEN
LEGACY_AUTH_BASE_URL        SKILLPLAZA_BASE_URL              SKILLPLAZA_PARTNER_KEY
SAAS_OIDC_ISSUER            SAAS_OIDC_CLIENT_ID              SAAS_OIDC_CLIENT_SECRET
SAAS_OIDC_REDIRECT_URI      SAAS_OIDC_SEAL_KEY               SAAS_OIDC_ALLOW_INSECURE_HTTP
```

**整个 OIDC 段都不在里面**，而漏掉它的症状恰好是「自己 local 能登、真实用户登不进」。
配 nprod 的字段基线取 **207 的 `/etc/rdwork-backend/test.env`**。

## 11. 另一处口径相反的变量

`SAAS_GATEWAY_BASE_URL` 在**本仓不许含 `/v1`**（含了启动即被形态闸拒绝），而 CodeSphere 侧
要求**含版本段**（`raytone-studio-api` 的 ConfigMap 实为 `…/gateway.raytone-nprod.svc.cluster.local/v1`）。

照抄 CodeSphere 的 configmap 会让本仓转发面启动即失败。反之若闸不存在，多带一段会实发
`…/v1/v1/messages`，平台回 404 而转发面如实透传上游 status/body ⟹ 用户 CLI 上看到
「端点不支持 / 模型不存在」，**我方配置错误伪装成平台能力缺失**，日志里连异常都没有。
