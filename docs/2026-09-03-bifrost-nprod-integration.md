# Bifrost LLM 网关接入 nprod 北京

上游 `maximhq/bifrost`，版本 **v2.0.0**（transports v2.0.0 是 2.0 线首个稳定版）。
不是本组织源码，**没有 repo、没有分支、没有 build target** —— 镜像从 Docker Hub 转推 cn ECR。

chart 放 `nprod-aws-beijing/middleware/bifrost`（与 nats / searxng 同类：第三方件），
ns 单开 **`bifrost`**（照 middleware 惯例：nats→ns nats、searxng→ns searxng）。

本文写清单与判据。

---

## 0. 已上线 / 仍缺（2026-09-03）

**已上线并验证通过**（判据全文见 §8，实测结果附在那里）：

- **ECR** `raytone-bifrost`（build-box 上手工建仓 + 转推）
- **镜像** `raytone-bifrost:v2.0.0`，ECR digest `sha256:dd628f6a72347853066c16e9190340a6eb125d7e7682d3e1f79c6c65122eac8c`
  （上游 docker.io 多平台 manifest list digest `sha256:cf71be9f…`；只推 linux/amd64 单平台层，
  所以两个 digest 不同是**正常**的，不是推错了）
- **RDS** 库 `bifrost_v2`（UTF8）+ 属主角色 `bifrost_user`；一次性 Job `bifrost-db-init` 建完**已删**
  （它的 spec 里带口令，不留在 etcd 里）
- **Secret** `bifrost/bifrost-secret` 三个 key（§5.1）
- **chart** `nprod-aws-beijing/middleware/bifrost`，app-of-apps 条目 `bifrost` `enabled: true`
- **Application `bifrost`** Synced + Healthy；ns `bifrost` 里 1 个 pod Running，Service ClusterIP `80→8080`

- **管理员账号 + `/v1` 鉴权**已开（§7A）；凭据在 §5.1 的 secrets 文件里
- **公网入口 `http://43.196.147.233:8092`** 已接线（§7，**带外 patch,一次性破例,已登记欠账**）

仍缺（**只有你能做**）：

**配 provider** —— 在 dashboard 里加（`http://43.196.147.233:8092`,用 §5.1 的管理员口令登录），
key 加密存 configstore（§5.3）。配完还要**建一个 virtual key** 才能打 `/v1`（管理员口令不管推理面,
见 §7A.1）。发一次真实请求成功才算"能用"。

不做（本轮）：cluster mode / 多副本 / semantic cache / MCP / 可观测性 connector。

## 1. 工作负载

| 项 | 值 |
|---|---|
| 镜像入口 | `ENTRYPOINT /app/docker-entrypoint.sh` + `CMD /app/main`（chart 不覆盖） |
| 端口 | `8080`（镜像内 `APP_PORT=8080` / `APP_HOST=0.0.0.0`）；Service `80 → 8080` |
| 一个端口三件事 | dashboard(UI) `/`、推理 API `/v1/*`、Prometheus `/metrics`，**全在 8080** |
| 探活 | `/health`（实测 200；`/metrics`、`/`、`/api/health`、`/v1/models` 也都 200） |
| 运行身份 | 镜像 `USER=1000:0` —— 所以 chart 里 `runAsGroup`/`fsGroup` 取 **0**，不是本仓惯用的 1000 |
| 副本 | 1，RollingUpdate（数据不在本地盘，无 RWO 卷约束） |
| bootstrap 耗时 | 实测 **8.0s**（两套 GORM migration + 一次 pricing datasheet 拉取）；`startupProbe` 给 3 分钟 |

★ `runAsGroup: 0` 是照上游设计来的：v1.6.4+ 的镜像把 `/app/data` 做成 group-0 属主 + 组可写，
专为「任意 UID + GID 0」形态（OpenShift restricted-v2）。且 `docker-entrypoint.sh` 的属主修复
**只在 uid 0 下执行** —— 非 root 跑时它不会帮你改权限，权限必须由 `fsGroup` 在挂载时就给对。

## 2. 数据库

| 项 | 值 |
|---|---|
| 实例 | `raytonelab-nprod-postgres.cbkqyakowgqn.rds.cn-north-1.amazonaws.com.cn:5432` |
| 库 / 属主 | **`bifrost_v2`** / **`bifrost_user`** |
| 用途 | **configstore 与 logstore 共用同一个库**（两个 store 各自建自己的表，不冲突） |
| 建表 | 启动时跑 GORM migration，不需要迁移工具、不需要单独的 migrate Job |
| 编码 | 必须 UTF8（RDS 默认满足，建后核一眼） |

`ssl_mode` 取 **`require`**。RDS 开了 `rds.force_ssl=1`，而 Bifrost 是 Go 侧（GORM/pgx），
`require` 就是 libpq 语义 —— 加密但不校验证书链，够用。

★★ **不要照抄 skill-plaza 的 `no-verify`**。那条是 node `pg` 8.x 把 `sslmode=require` 当
`verify-full` 处理、撞上 RDS 的 Amazon 私有 CA 而 `SELF_SIGNED_CERT_IN_CHAIN` 的**特有坑**，
跟 Go 客户端没有关系。两边的正确取值不同，别互相"统一"。

## 3. 不挂 PVC（与 skill-plaza 相反）

两个 store 都在 RDS，`/app/data`（`APP_DIR`）只剩启动期临时文件 ⟹ **emptyDir**。

顺带避开 skill-plaza 踩过的死锁：`gp3` 是 `WaitForFirstConsumer`，PVC 要等 pod 被调度才绑定，
而 ArgoCD 等一个 wave Healthy 才推进下一 wave，`Pending` 的 PVC 在它眼里是 Progressing ——
把 PVC 排在 Deployment 之前的 wave 会两边互等。这里没有 PVC，也就没有这个问题，
同时不占 ns 的 `persistentvolumeclaims` 配额。

## 4. ★★ 会静默失败 / 反直觉的四个点

### 4.1 setup token 不会自动生成 —— 缺了 dashboard 就没法初始化

首启日志里的原话（实测）：

```
No admin account is configured for this Bifrost instance yet, and
no setup token is configured. Set setup_token in config.json (or
the BIFROST_SETUP_TOKEN environment variable) before creating the
first admin account — requests to create it will be rejected until
a setup token is configured.
```

★ 这是 **warn 不是 error**，服务照常起、探针全绿、`/` 返回 200 —— 但**创建第一个管理员的请求会被拒**。
所以 `BIFROST_SETUP_TOKEN` 必须在**首次上线前**就进 Secret，不能等发现登不上再补。

### 4.2 连不上 PG 会**静默退回 SQLite**，探针照样全绿

不给 `config.json` 时的实测日志：

```
config file not found at path: /app/data/config.json, initializing with default values
connecting to sqlite database
[configstore] starting migration init
```

它会在 `APP_DIR` 下自建 `config.db` / `logs.db` 然后正常服务。⟹ **判「PG 真接上了」不能看探针、
不能看 pod Running**，只能去 `bifrost_v2` 里看有没有表（§8 判据 3）。

读取路径就是 `APP_DIR/config.json` = **`/app/data/config.json`**，所以 ConfigMap 必须
`subPath` 挂到这个精确路径（嵌套在 emptyDir 挂载点内部）。

### 4.3 pricing datasheet 是**外网依赖**，中国区实测能通但慢

Bifrost 启动时拉 `getbifrost.ai/datasheet`（定价表）并持久化到 configstore。
air-gapped 环境下这条失败会让 `/v1/models` 的后台 goroutine nil 解引用 panic（上游 issue #2329）。

cn-north-1 实测（build-box，走自己的 EIP）：

| URL | 结果 |
|---|---|
| `https://getbifrost.ai/datasheet` | **200**，5.8s |
| `https://www.getbifrost.ai/schema` | **200**，2.4s |
| `https://registry-1.docker.io/v2/` | **000 / 12s 超时**（这就是必须转推 ECR 的原因） |

且首启后 SQLite 的 `config.db` 涨到 27MB —— 定价表确实落库了，`/v1/models` 返回 `{"data":[]}` 不 panic。

★ 集群侧走的是 **NAT EIP `52.80.58.223`**，与 box 的 EIP 不是同一条出口，**上线后要在 pod 日志里再确认一次**。
真不通的话，v2.0.0 新增的 `BIFROST_SCHEMA_URL` 与 `framework.pricing.pricing_url` 是唯一可配的出口
（`DefaultPricingURL` / `DefaultModelParametersURL` 在老版本是硬编码的，上游 issue #3238）。

### 4.4 一条无害的 warn，别当故障

```
git binary not found — Claude Code / Codex marketplace routes disabled
```

镜像里没有 git 二进制，只影响 Claude Code / Codex 的 marketplace 路由，与网关本职无关。

### 4.5 `$schema` 那条 warn 是**故意不消**的

启动时会打一个黄框：

```
config file /app/data/config.json does not include a "$schema" location. Set it to
"https://www.getbifrost.ai/schema" or your mirrored schema location to enable IDE validation.
```

**刻意留着。** 它的作用是「enable IDE validation」—— 纯粹方便人在编辑器里改 config.json，
对运行时没有任何影响。为消掉一条 cosmetic warn 而在中国区给启动路径加一个外网 URL 依赖，
是坏交易。真要消：v2.0.0 支持 `BIFROST_SCHEMA_URL` / `schema_url` 指向内网镜像位置。

## 5. 配置

### 5.1 Secret `bifrost/bifrost-secret`（带外手建，同 `skill-plaza-secret` 先例）

| key | 说明 |
|---|---|
| `PG_PASSWORD` | `bifrost_user` 的口令 |
| `BIFROST_ENCRYPTION_KEY` | `openssl rand -base64 32`。★ **丢了 = configstore 里所有已配的 provider key 全部不可恢复** |
| `BIFROST_SETUP_TOKEN` | 见 §4.1，缺它 dashboard 初始化不了 |

明文备份：`deploy/raytone-nprod-aws-beijing/secrets/raytone-nprod-bifrost.json`（600，非 git）。

### 5.2 ConfigMap 两个，不能合并

- `bifrost-config` —— 给 `envFrom` 用：`PG_HOST` / `PG_PORT` / `PG_USER` / `APP_*` / `LOG_*`
- `bifrost-config-json` —— 装 `config.json`，`subPath` 挂到 `/app/data/config.json`

★ 合并会把整个 `config.json` 当成一个环境变量灌进容器（同 gateway 的 `configmap.yaml` /
`configmap-yaml.yaml` 分法）。两个 CM 都进 Deployment 的 `checksum/*` 注解 —— 本 chart 用
`envFrom` + 挂载文件，两者都不会因 CM 变更自动重启 pod，没有 checksum 就是
「ArgoCD 同步了 cm 但配置没生效」。

### 5.3 config.json 里**只写非密钥**

口令用 `"env.<VAR>"` 间接引用（Bifrost 原生支持），实际值来自 Secret。
provider / virtual key / governance 规则**一概不写 config.json** —— 在 dashboard 里配，
靠 `BIFROST_ENCRYPTION_KEY` 加密存 configstore，这样上游厂商密钥不进 git、不进 ConfigMap。

`config_store.enabled: false` 是「全部配置只读 config.json、UI 不能改」的模式 —— 本环境**不用**它。

## 6. 镜像转推（build-box `03-nprod-aws-beijing`，`71.132.3.216`）

★ **不在 `build-push-nprod-aws-beijing.sh` 的 target 列表里**（同 `raytone-searxng` / `raytone-kafka-admin`）。
它不是源码构建，没有 repo 可 checkout。升级 = 重跑一次下面这段，再改 chart 里的 `image.tag`。

```bash
ssh root@71.132.3.216
export AWS_REGION=cn-north-1 AWS_DEFAULT_REGION=cn-north-1   # ★ box 上没有 isoftstone-china-self profile，走实例角色
docker pull maximhq/bifrost:v2.0.0                            # 走 daemon.json 的 registry-mirror
aws ecr describe-repositories --repository-names raytone-bifrost >/dev/null 2>&1 \
  || aws ecr create-repository --repository-name raytone-bifrost \
       --image-scanning-configuration scanOnPush=true \
       --tags Key=Project,Value=raytonelab Key=Environment,Value=nprod \
              Key=Region,Value=cn-north-1 Key=ManagedBy,Value=manual-mirror
aws ecr get-login-password | docker login --username AWS --password-stdin \
  550022519931.dkr.ecr.cn-north-1.amazonaws.com.cn
docker tag  maximhq/bifrost:v2.0.0 550022519931.dkr.ecr.cn-north-1.amazonaws.com.cn/raytone-bifrost:v2.0.0
docker push 550022519931.dkr.ecr.cn-north-1.amazonaws.com.cn/raytone-bifrost:v2.0.0
```

两条 tag 规范上的差异，别按业务服务的习惯办：

- tag 用**上游版本号** `v2.0.0`，不套 `nprod-<sha7>-<ts>`（那是给源码构建的）。
- `docker login` 会打一条 `error saving credentials … not implemented` —— 是 credential helper
  在 box 上不支持保存，**push 本身是成功的**，看 push 的输出为准。
- push 输出会提示 `Not all multiplatform-content is present and only the available
  single-platform image was pushed` —— 预期行为（只 pull 了 amd64，对齐 EKS worker）。

★ **box 连不到 RDS**（安全组只放行 EKS 节点）。任何要连库的动作（建库、查表）都必须在集群内做。

## 7. 对外暴露 —— 8092 已开（带外，破例）

**入口**：`http://43.196.147.233:8092`（明文 HTTP，无 TLS，与其它入口同形态）。
`tcp-services` 键 `"8092": "bifrost/bifrost:80"` + controller Service 端口 `tcp-8092`。

### 7.1 ★★ 这两个改动是带外的，是一笔登记在案的欠账

两个对象**都不在任何 GitOps 仓里**：ConfigMap `ingress-nginx/tcp-services` 与
Service `ingress-nginx-public-controller` 的端口列表，都是 live patch 维护的
（`deploy/raytone-nprod-aws-beijing/02-外部访问-design.md` §6 记的历史欠账）。
**`helm upgrade` ingress-nginx 会把手工加的端口全部丢掉**，集群重建同理。

本次是**亚明总 2026-09-03 明确的一次性破例授权**（默认规矩是「改配置走 GitOps 不要 patch 线上」）。
破例的执行纪律，下次照办：

1. **先存回退快照**：`kubectl -n ingress-nginx get cm tcp-services -o yaml` 与
   `get svc ingress-nginx-public-controller -o yaml` 各存一份，回退用 `kubectl replace -f`。
2. **只做加法**：ConfigMap 用 `--type merge` 只加一个键；Service 用
   `--type json` `{"op":"add","path":"/spec/ports/-"}` 追加到末尾。**不要整体 replace**。
3. **改完与快照逐字对拍**，确认原有 11 项一字未动（本次已验：ConfigMap 与 Service 两边
   原 11 项全部逐字未变，只多出 8092）。
4. **回归现有端口**：8084/8086/8091 应 200；**8085 gateway 与 8087 billing-openapi 根路径 404
   是正常形态**，别当成被打挂了。

### 7.2 为什么「GitOps 正解」不是顺手能做的

`tcp-services` 是独立 ConfigMap，**可以**单独交给一个 ArgoCD app；但 controller **Service**
属于 ingress-nginx 的 helm release，ArgoCD 再去管它就是两个 owner 打架。所以正解是
**把整个 ingress-nginx 装到 ArgoCD 下**（wrapper chart，形如仓里 `observability/`），
用官方 chart 的 `tcp:` values 键一次声明全部端口 —— 那个键会**同时**生成 tcp-services
ConfigMap 和 controller Service 的端口。

代价是它动的是现有 11 个端口共用的入口层：当前 live 的 NLB 名 / subnet / EIP allocation /
cross-zone 注解、aliyun 镜像地址、`--tcp-services-configmap` 参数必须一字不差抄进仓里，
抄漏一项，一次 sync 就可能把 studio / platform / admin / argocd / gateway / landing 全打掉。
**该单独开窗做**，顺带清掉 8081 那条指向已停服 `codesphere-frontend-saas` 的死映射。

### 7.3 端口占用（2026-09-03 现值）

8081（死映射）、8082 user-web（`::PROXY`）、8083 admin-web、8084 argocd、8085 gateway、
8086 landing、8087 billing-openapi、8088 raytone-studio-web、8089 rdwork-api、
8090 rdwork-gateway、8091 skill-plaza、**8092 bifrost**。**下一个可用是 8093。**

## 7A. 鉴权 —— 公网暴露的前提，已开

**顺序不能反**：先建管理员 + 开 `/v1` 鉴权，**再**接线公网。反过来就是把一个无鉴权的
LLM 网关挂到裸 IP + 明文 HTTP 上，谁扫到都能白用你配的上游 key。

一次 `PUT /api/config` 改了三样（凭据在 §5.1 的 secrets 文件里）：

| 字段 | 值 | 说明 |
|---|---|---|
| `auth_config.is_enabled` + `admin_username` / `admin_password` | `true` + `admin` / 24 位随机 | 建出第一个管理员；请求体里还要带 `auth_config.setup_token`（= `BIFROST_SETUP_TOKEN`） |
| `client_config.enforce_auth_on_inference` | `false` → **`true`** | schema 原话「Require auth (VK, API key, or user token) on inference endpoints」 |
| `client_config.log_retention_days` | `0` → **30** | ★ 被迫改，见下 |

★ **`log_retention_days` 是被迫改的，不是我想改**：PUT 的校验器要求 `>= 1`，而**存量默认值是 `0`**
（= 永久保留）—— 也就是**存量值过不了它自己的校验**，任何一次 `PUT /api/config` 都必须显式给一个
`>=1` 的值，「保持永久保留」通过 API 表达不出来。取 30 天（RDS 是 db.t3.small / 20 GiB 自动扩到 200 GiB）。

★ **PUT 是整体替换,不是 patch**：只发 `{"auth_config":{...}}` 会让 `client_config` 落到零值并被校验拒绝。
正确做法是 **GET `/api/config` → 改字段 → 整体 PUT 回去**。

### 7A.1 ★★ 「匿名 /v1 是否被拦」在没配 provider 时测不出来

开完 `enforce_auth_on_inference` 后匿名 POST `/v1/chat/completions` 得到的是
**`400 could not auto resolve a provider`**，不是 401 —— 很容易误判成「鉴权没生效」。
带一个**伪造的 x-bf-vk** 也是同样的 400（不是 401）。原因：**provider 配置解析排在鉴权检查之前**。

判它的正确办法是**临时建一个打到死端口的探针 provider**（`base_url: http://127.0.0.1:1`、
假 key），让解析这一环过掉，然后匿名打一次；测完删掉。本次实测结果：

```
匿名 POST /v1/chat/completions
→ 401 {"type":"virtual_key_required",
       "message":"virtual key is required. Provide a virtual key via the x-bf-vk header."}
```

★ **管理员口令拿不到 `/v1`** —— 带 basic auth 的同一请求也是同样的 401。
推理面只认 **virtual key**，dashboard 口令不通用；要用 `/v1` 必须先在 UI 里建 virtual key。

### 7A.2 公网上的匿名可见面（实测，含配了 provider 的情况）

| 路径 | 匿名 | 说明 |
|---|---|---|
| `/health` | **200** | 只回 `{"components":{"db_pings":"ok"},"status":"ok"}`；探针要用，必须公开 |
| `/` | **200** | 只是 SPA 外壳 HTML，背后数据面全 401 |
| `/v1/models` | **200 `{"data":[]}`** | ★ 已实测：即使配了 provider（2 key / 4 model），匿名仍返回空数组，**不泄露模型清单** |
| `/metrics`、`/api/config`、`/api/providers`、`/api/logs` | **401** | 管理面全封 |
| `POST /v1/*` | **401** `virtual_key_required`（配了 provider 时） | 见 §7A.1 |

## 8. 判据

`pod Running` 不是判据。至少这五条：

```bash
kubectl --context raytone-nprod-cn-north-1 -n argocd get app bifrost \
  -o custom-columns=SYNC:.status.sync.status,HEALTH:.status.health.status      # Synced + Healthy
kubectl --context raytone-nprod-cn-north-1 -n bifrost port-forward svc/bifrost 8080:80
```

### 2026-09-03 首次上线实测结果

| # | 判据 | 实测 |
|---|---|---|
| 1 | Application `bifrost` Synced + Healthy | ✅ rev `d197b22e` |
| 2 | `/health` | ✅ 200，body `{"components":{"db_pings":"ok"},"status":"ok"}` |
|   | `/` dashboard | ✅ 200，返回 SPA `<!doctype html>` |
|   | `/metrics` | ✅ 200（Prometheus 文本；`bifrost_*` 序列要有流量后才出，`go_*` 已在） |
|   | `/v1/models` | ✅ 200 `{"data":[]}`（无 provider 时空数组，**不 panic** —— §4.3 那条外网路走通了） |
| 3 | `bifrost_v2` 里真有表 | ✅ **63 张**：`config_*` / `governance_*`（configstore）+ `logs` / `mcp_tool_logs`（logstore）**同库共存** |
|   | 编码 / 属主链 | ✅ `UTF8`；库属主 `raytone`、schema `public` 属主 `bifrost_user`（db-init 序列的预期形态） |
| 4 | datasheet 从集群 NAT 出口拉到了 | ✅ **`governance_model_pricing` 4308 行** —— 这是有数据的正面证据，不是"没报错" |
|   | 日志 warn / error | ✅ 9 条 warn、**0 条 error**；三类 warn 全部已知无害：`$schema` 未配（IDE 校验用，§4.5）、无管理员账号（§0）、`git binary not found`（§4.4） |
| 5a | 建管理员 + 开 `/v1` 鉴权 | ✅ 已做（§7A）；匿名 `/v1` 实测 `401 virtual_key_required`，管理面全 401，公网匿名面只剩 `/health` + SPA 外壳 + 空 `/v1/models` |
| 5b | 公网入口 | ✅ `http://43.196.147.233:8092/health` → 200；与快照对拍确认现有 11 个端口逐字未变；8084/8086/8091 回归 200 |
| 5c | 配 provider + 建 virtual key + 发真实请求 | ⏳ **待你做**（需要上游厂商 key） |

### 复跑命令

```bash
kubectl --context raytone-nprod-cn-north-1 -n argocd get app bifrost \
  -o custom-columns=SYNC:.status.sync.status,HEALTH:.status.health.status      # Synced + Healthy
kubectl --context raytone-nprod-cn-north-1 -n bifrost port-forward svc/bifrost 8080:80
```

1. Application `bifrost` **Synced + Healthy**。
2. `/health` 200 且 body 里 `db_pings: ok`；`/` 是 dashboard HTML；`/metrics` 是 Prometheus 文本；
   `/v1/models` 200 且进程不崩（专门验 §4.3 那条外网路）。
3. **★ `bifrost_v2` 里真有表**，属主链正确。这是「PG 真接上了」的硬证据 —— 见 §4.2，退回 SQLite 时探针全绿。
   查表要另起一次性 pod：`prisma db execute` **只执行不回显**（SELECT 拿不到结果），
   用 `raytone-codesphere-saas` 镜像里的 psycopg2 才读得到。
   ★ 更快的旁证:日志里 `[logstore] skipping migration … for dialect postgres` 与
   `postgres pool tuned …` 直接点明了 dialect —— 退回 SQLite 时那行会是 `connecting to sqlite database`。
4. pod 日志里**没有** datasheet / schema 拉取失败，且 `governance_model_pricing` 有行
   （集群走 NAT 出口 `52.80.58.223`，与 build-box 的 EIP 不同路，必须单独确认）。
5. 用 §5.1 的 `BIFROST_SETUP_TOKEN` 建出第一个管理员账号、进 UI 加一个 provider、发一次真实请求成功 ——
   只有这条说明"能用"，前四条只说明"起来了"。
