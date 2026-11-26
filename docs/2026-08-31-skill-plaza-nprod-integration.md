# 智能体广场 SkillPlaza 接入 nprod 北京

源码仓 `raytone-lab/skill-plaza-standalone`，分支 **`test`**（PG 改造在此分支，`main` 仍是 SQLite）。
**单进程全包**：一个 Node 进程同时提供前端页面 + `/api` + skill zip，所以只有一个镜像、一个 Deployment。

本文写清单与判据。仓内说明见该仓 `DEPLOY.md`。

---

## 0. 已就位 / 仍缺（2026-08-31）

已就位：

- **库** `plaza_v2` + 属主角色 `plaza_user`（最小权限，实连验证 SSL 与建表权限，空库）
- **Secret** `skill-plaza-secret`：`DATABASE_URL`（含 `?sslmode=no-verify`，见 §4.1）+ `JWT_SECRET`（64 位随机）
- **ECR** `raytone-skill-plaza`（build-box `ensure_repo` 自动创建）
- **镜像** `nprod-d2e5f39-20260831-1803`，已在集群内实测：非 root 可跑、可写卷、可连库
- **chart** `nprod-aws-beijing/skill-plaza`，app-of-apps 条目 `skill-plaza`，均 `enabled: false`
- **build-box** target `skill-plaza` 已接线并同步到 box

仍缺：

1. 对外端口（`tcp-services` + controller Service）
2. 翻 `enabled=true`，然后**开窗跑一次 seed**（§4.3）
3. 41 个 env 里除最小集之外的集成配置（§5.2）

## 1. 工作负载

| 项 | 值 |
|---|---|
| 入口 | `npm run start --workspace apps/server`（镜像默认 CMD 已是这条） |
| 端口 | `8787`；Service 暴露 `80` → `8787` |
| 探活 | `/api/health` → `{"ok":true,"base":"/"}` |
| 副本 | **1**，`strategy: Recreate` |
| 运行身份 | `USER node`（uid/gid 1000） |

## 2. 数据库

| 项 | 值 |
|---|---|
| 实例 | `raytonelab-nprod-postgres.cbkqyakowgqn.rds.cn-north-1.amazonaws.com.cn:5432` |
| 库 / 属主 | **`plaza_v2`** / **`plaza_user`** |
| 建表 | 启动时幂等执行 `schema.pg.sql`，不需要迁移工具 |

建库需 `createdb`，实例上只有 `raytone` 与 `rdsadmin` 具备。★ **PG 16+ 起，非 superuser 建库
必须先是目标 owner 角色的成员**：

```sql
CREATE ROLE plaza_user LOGIN PASSWORD '<强随机>';
GRANT plaza_user TO raytone;          -- ★ 少这句下一句必失败
CREATE DATABASE plaza_v2 OWNER plaza_user;
```

`PG_SCHEMA` 留空（用 `public`）。该仓支持用它把表隔离到独立 schema，但 nprod 按约定单开库，不需要。

## 3. 持久化：必须挂 PVC

PG 只解决了数据库。以下三个目录仍在**本地磁盘**，且全仓**没有任何 S3/OSS 支持**：

| 目录 | 内容 | 丢了会怎样 |
|---|---|---|
| `data/uploads` | UGC 上架的技能包 | **真丢，不可再生** |
| `data/commercial-zips` | 178 个商业 skill 包 | 可重建（下次启动重打） |
| `data/gh-zips` | GitHub skill zip 缓存 | 可重建 |

| 项 | 值 |
|---|---|
| SC | `gp3`（默认，`ReclaimPolicy=Retain`，支持扩容） |
| 模式 / 容量 | `ReadWriteOnce` / `10Gi` |
| 挂载点 | `/app/apps/server/data` |
| 保护 | PVC 带 `argocd.argoproj.io/sync-options: Delete=false` |
| sync-wave | **必须与 Deployment 同 wave（都是 2）** |

★★ PVC 不能排在 Deployment 前面。`gp3` 是 `WaitForFirstConsumer`，PVC 要等 pod 被调度才绑定；
而 ArgoCD 等一个 wave 变 Healthy 才推进下一 wave，`Pending` 的 PVC 在它眼里是 Progressing。
把 PVC 放更早的 wave 会死锁（2026-08-31 首次上线实测踩过，原本是 wave -4）：

```
ArgoCD: waiting for healthy state of /PersistentVolumeClaim/skill-plaza-data
PVC:    WaitForFirstConsumer — waiting for first consumer to be created before binding
```

「卷要先于工作负载存在」只对 `Immediate` 绑定的 SC 成立，对 `WaitForFirstConsumer` 相反。

★ 挂载点不会遮盖镜像内容：`.dockerignore` 排除了 `apps/server/data`，镜像里该路径为空。
商业 skill 的**素材**在镜像内 `apps/server/seed-skills/commercial`（进镜像），**成品 zip** 才在卷上。

★ RWO 卷决定了 `replicas: 1` + `Recreate`：RollingUpdate 时新旧 pod 同时要求挂同一个卷，
若落在不同节点，新 pod 会卡在 Multi-Attach error 而旧 pod 不退 —— 发版静默卡死。

## 4. ★★ 会静默失败的三个点

### 4.1 `DATABASE_URL` 必须带 `?sslmode=no-verify`

RDS 开了 `rds.force_ssl=1`。集群内实测三种取值：

| sslmode | 结果 |
|---|---|
| `require` | **FAIL** `SELF_SIGNED_CERT_IN_CHAIN` |
| **`no-verify`** | **OK** `ssl=true` |
| 不带参数 | **FAIL** `28000 no pg_hba.conf entry`（服务端拒绝非 TLS） |

原因：`pg` 8.23 把 `sslmode=require` 当 `verify-full` 处理（启动时会打一条 SECURITY WARNING
说明这点），于是校验证书链、撞上 RDS 的 Amazon 私有 CA 而失败。

★ `pg` v9 / `pg-connection-string` v3 之后 `require` 会改为 libpq 语义（加密不校验），
届时 `no-verify` **依然有效**。所以不要"顺手把 `no-verify` 改成更规范的 `require`" ——
现在会立刻炸，升级后又会静默降级。

### 4.2 `PUBLIC_BASE_PATH` 必须是**空串**，不能填 `/`

该值同时影响**构建期**与**运行期**，且构建期会拼接：

| 取值 | `VITE_BASE_PATH` | vite `base` | 结果 |
|---|---|---|---|
| `/plaza`（镜像默认） | `/plaza/` | `/plaza/` | 挂子路径 |
| `/` | **`//`** | `//` | 浏览器按**协议相对 URL** 解析，去请求主机名 `assets`，页面资源全 404 |
| **空串** | `/` | `/` | 根路径；`VITE_API_BASE_URL=''` 同源；运行期 `BASE=''`，API 在 `/api/*` |

nprod 对外是裸 IP + 高端口的 L4 透传，没有 `/plaza` 这层路径，所以要根路径 ⟹ 空串。
build-box 的 target spec 里已固定 `--build-arg PUBLIC_BASE_PATH=`。**改它必须重新构建镜像。**

### 4.3 `npm run seed` 会先删表，只能跑一次

`apps/server/src/seed.ts` 第一步是 `DELETE FROM skills; DELETE FROM industries;`。它自称"幂等"
指的是重跑结果一致，**前提是只在初始化时跑**；重复执行会清掉内容表连同之后的人工/UGC 改动。

- 容器入口**已不再自动 seed**（`test` 分支 commit `9adc2e6f` 修掉；PG 后原先的
  `[ -f .../plaza.db ] ||` 判断恒为真，等于每次启动清一次库）
- chart 里的 Job 由 `values.seed.enabled` **开窗**控制，默认 `false`；**刻意不加**
  `Replace=true`（那是 rdwork migrate Job 的做法，那边真幂等；这里加了等于每次发版清库）

用法：首次部署完成 → `seed.enabled=true` → sync → 确认 Job `Completed` → **立刻改回 `false`** 并 sync。

★ 商业 skill / 知识库 / 公共 MCP / packs / flow-demo **不用**本 Job —— 它们由服务启动时的
`index.ts::runSeeds` 自己跑，全部 `ON CONFLICT` + zip 存在则跳过，幂等。

### 4.4 集成失败不影响健康状态

`runSeeds` 把每个 seed 都包在自己的 `try/catch` 里，失败只 `console.error`。所以
**集成挂了服务照样 healthy、探针全绿，功能却是残的**（与 rdwork-backend 的 fail-fast 相反）。
判功能是否正常不能只看探针，要看启动日志里有没有 `[knowledge] seed failed` 这类行。

## 5. 配置

### 5.1 Secret（`skill-plaza-secret`）

`DATABASE_URL`、`JWT_SECRET`（镜像默认值是 `change-me-in-prod`，**必须覆盖**，否则登录态可伪造）

### 5.2 ConfigMap 最小集与留空项

已配：`NODE_ENV=production`、`PORT=8787`、`PUBLIC_BASE_PATH=""`、`PG_POOL_MAX=10`

刻意留空（按最小可跑上线，逐项验证后再加）：旧的直接身份源配置 `AUTHING_*` / `AUTH0_*` /
`RUIDONG_SSO_*`、`GITHUB_TOKEN` / `KB_VECTOR` / `KB_EMBED_*` / `HF_ENDPOINT` /
`ISS_PUBLIC_KBS` / `PARTNER_API_KEYS` / `SEARCH_API_KEY` / `WORKSPACE_*` / `SECRETS_KEY` /
`ADMIN_EMAIL` / `ADMIN_PASSWORD`

SkillPlaza 作为 `raytone-studio` 产品的一个客户端，统一登录应接 SaaS User OIDC Broker，不能
复制平台内部 Authing App 配置。nprod/test 与上海 UAT 的 Broker 白名单分别登记：

- `http://43.196.147.233:8091/api/auth/sso/authing/callback`
- `http://47.117.160.186:8091/api/auth/sso/authing/callback`

客户端仍需在自己的后端实现 Authorization Code + S256 PKCE、state/nonce 校验和本地会话；白名单
登记不会自动为 SkillPlaza 增加登录路由。产品 token 可与同产品的其他客户端复用，OIDC Secret
不能写入前端或本文件。

★ 本仓**没有**"配一缺一即拒绝启动"的成组闸（与 rdwork-backend 不同），缺失的集成会降级。
但 nprod 出网受限（实测 `api.agentmatrix.pro:443` 不通、`test.iruidong.com:443` 通），
依赖境外服务的集成大概率不可用。

## 6. 构建（build-box `03-nprod-aws-beijing`）

| 项 | 值 |
|---|---|
| target | `skill-plaza` |
| ECR | `raytone-skill-plaza` |
| build-arg | `--build-arg PUBLIC_BASE_PATH=`（空串，见 §4.2） |
| 源分支 | `test` |

★ **`sharp` 会让构建在中国区必然失败，除非改源。** `sharp@0.32.6` 由
`@xenova/transformers` 传递引入，postinstall 去 GitHub Releases 拉 libvips
（`libvips-8.14.5-linuxmusl-x64.tar.br`）。build-box 到 `github.com` 的 HTTPS 不通
（curl 实测 `HTTP 000`），npm ci 稳定失败于 `sharp: Installation error: Request timed out`。

已在该仓 Dockerfile 加三个可覆盖 ARG（commit `d2e5f39d`），默认指向 npmmirror
（实测该文件 `HTTP 200 / 6841811B`）：

```
NPM_REGISTRY / SHARP_BINARY_HOST / SHARP_LIBVIPS_BINARY_HOST
→ 以 npm_config_* 形式导出（npm 把这类环境变量当配置读，postinstall 才拿得到）
```

★ **build-box 连不到 RDS**（安全组只放行 EKS 节点，实测 `ETIMEDOUT 10.60.56.194:5432`）。
所以任何需要连库的动作（手工跑 seed、查库）都必须在集群内做，不能在 box 上做。

## 7. 对外暴露

nprod 公网入口是 `ingress-nginx-public-controller`（NLB `43.196.147.233`），端口映射在
**手工维护**的 `ingress-nginx/tcp-services`，且 controller Service 也要同步加端口。
两者都**不在 GitOps 里**，`helm upgrade` 会丢掉手工加的端口。

现有占用：8081（死映射，指向已停服的 `codesphere-frontend-saas`）、8082 user-web、
8083 admin-web、8084 argocd、8085 gateway、8086 landing、8087 billing-openapi、
8088 raytone-studio-web、8089 rdwork-api、8090 rdwork-gateway。**SkillPlaza 用 8091。**

## 8. 判据

`pod Running` 不是判据。至少：

```bash
curl -sS http://43.196.147.233:8091/api/health          # 200 且 {"ok":true,"base":"/"}
curl -sS http://43.196.147.233:8091/ | head -c 200      # 200，SPA index（注意资源路径无 /plaza 前缀）
```

再加三条：

1. 首页引用的 `/assets/*.js` 能取到 200（验 §4.2 的 base 没写错）
2. PVC 已 `Bound`，且 `data/commercial-zips` 里有 zip（验首启 seed 跑过）
3. 启动日志里没有 `[* ] seed failed`（验 §4.4 的静默降级没发生）
