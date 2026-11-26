# Raytone Studio + SkillPlaza 接入国内生产(prod-aliyun-beijing)

新增三个工作负载:`raytone-studio-api`(FastAPI)、`raytone-studio-web`(nginx SPA)、
`skill-plaza`。不修改既有业务服务。三个 chart 与 App-of-Apps 条目默认 `enabled: false`。

**照抄源是 `uat-aliyun-shanghai`,不是 `nprod-aws-beijing`** —— nprod 那版早一代,缺
`PLAZA_API_URL`、`plaza.existingSecret` 与 OSS 的 `AWS_*_CHECKSUM_*` 兜底。

## 配置来源

| 配置 | 值 |
|---|---|
| Kubernetes namespace | `raytone-prod-aliyun-beijing` |
| Studio 对外入口 | `https://studio.iruidong.com` → 223 OpenResty(443)→ NLB **8088** → `raytone-studio-web:80` |
| Plaza 对外入口 | `https://plaza.iruidong.com` → 223 OpenResty(443)→ NLB **8091** → `skill-plaza:80` |
| OIDC issuer(Broker) | `https://platform.iruidong.com/api` |
| Studio callback | `https://studio.iruidong.com/oidc/callback` |
| Plaza callback | `https://plaza.iruidong.com/api/auth/sso/authing/callback` |
| Partner OpenAPI | `codesphere-ops-billing-openapi.raytone-prod-aliyun-beijing` |
| 模型 Gateway(集群内) | `gateway.raytone-prod-aliyun-beijing/v1` |
| 模型 Gateway(沙箱侧) | `https://api.iruidong.com/v1` |
| 对象存储 | 桶 `raytone-prod-aliyun-bj-myfiles`,**公网** endpoint `https://oss-cn-beijing.aliyuncs.com`,AK/SK 复用 Secret `codesphere-ops-user-api-oss` |
| Studio 库 / 角色 | `codesphere_public_saas` / `codesphere_public_saas_user` |
| Plaza 库 / 角色 | `plaza` / `plaza_user` |
| Studio Redis | `r-2ze28c6ad1a0f834` **db3**(db0 被仍在跑的 `codesphere-saas` 占用) |
| ACR | `raytone-prod/{raytone-studio-api,raytone-studio-web,raytone-skill-plaza}` |

## 已就位

- 三套 chart(`prod-aliyun-beijing/{raytone-studio-api,raytone-studio-web,skill-plaza}/`)
- App-of-Apps 三个 child Application(`enabled: false`,启用清单见其注释)
- `codesphere-ops-user-api-config` 的 `SAAS_SSO_*` 五键(broker 代码已在正在运行的
  `prod-248ea98` 镜像里,**不需要重建 user-api**;改完必须 `rollout restart`,该 Deployment
  没有 `checksum/config` 注解)
- 两库两角色 + `public` schema 属主修正(见下"建库"节)
- ACR 三个 repo;`raytone-studio-api` 已有镜像 `prod-82d1c66-20260907-1440`
- DNS:`studio.iruidong.com` / `plaza.iruidong.com` 均已解析到 223(`36.110.67.109`)
- TLS:通配证书 `ssl/iruidong.com.crt`(SAN `*.iruidong.com` + `iruidong.com`,2026-11-28 到期)

## 待办

| 项 | 说明 |
|---|---|
| `SAAS_PRODUCT_TOKEN` | 在国内 prod Admin 建/启用 Raytone Studio(slug `raytone-studio`,`billingMode=SUBSCRIPTION`)+ 套餐 + 启用态 `ModelAccess`,再签发。明文只在生成窗口显示一次 |
| `AGENTSPHERE_KEY` | 定生产是否单独签一把(nprod/上海共用一把) |
| `AGENTSPHERE_TEMPLATE_NAME` | 定生产 Pi 模板。**不建议直接用 `codesphere-pi-public-saas-test-*`** —— 上海已从 `test-v3` 漂到 `test-v4`,说明它不受生产变更管控。配错不影响启动,只在建沙箱时失败 |
| `raytone-studio-web` 镜像 | 需先让 `.env.public-saas-prod` 进到 `prod` 分支(否则构出的产物 `VITE_SAAS_PORTAL_URL` 为空,构建仍成功) |
| `skill-plaza` 镜像 | 源码仓需先有 `prod` 分支 |
| L4 映射 | `kube-system/tcp-services` 加 8088/8091 键 + `kube-system/nginx-ingress-lb` 补两个端口(**带外对象,不在本仓**) |
| 223 server 块 | 见下 |

## 建库(已执行,重建环境时照此)

`platform/db-init-job.yaml` 整体停用,库/角色手工建。master 凭据在 ConfigMap
`raytone-db-master`(非 superuser,但有 `createdb` + `createrole`)。执行载体:ACR 的
`raytone-prod/pg-client:16-alpine` 起临时 Pod + `envFrom` 该 ConfigMap,**必须带
requests/limits 四项**否则被 ResourceQuota 拒。

```sql
CREATE ROLE codesphere_public_saas_user LOGIN PASSWORD '<gen>';
CREATE DATABASE codesphere_public_saas OWNER codesphere_public_saas_user;
CREATE ROLE plaza_user LOGIN PASSWORD '<gen>';
CREATE DATABASE plaza OWNER plaza_user;

-- ★★ 必做,漏了建表一定失败:CREATE DATABASE 之后 public schema 的属主是**创建者**,
--    而本实例 PUBLIC 的 CREATE 已被收回(PG15+ 默认)⟹ 属主角色建表报
--    ERROR: permission denied for schema public
ALTER SCHEMA public OWNER TO codesphere_public_saas_user;
ALTER SCHEMA public OWNER TO plaza_user;           -- 在 plaza 库里执行
GRANT USAGE ON SCHEMA public TO readonly_viewer;   -- 两库各执行一次,与其余业务库惯例对齐
```

验收判据是**用新角色实连建一张表再删**,不能只看 `CREATE DATABASE` 成功。
改完 ACL 应与 `ruidong_billing` / `tokenplatform` 同形态:
`{owner=UC/owner,=U/owner,readonly_viewer=U/owner}`。

★ `plaza` 必须是**全新空库**,绝不能从任何现有环境导入/恢复 —— skill-plaza 全仓只有
`CREATE TABLE IF NOT EXISTS`、`ALTER TABLE` 零出现,复用老库会把缺列状态一起继承且无补列通路。
反过来说,空库首启会按当前 `schema.pg.sql` 建全列(含 `packs.nickname` / `nickname_en`),
所以国内 prod 会是唯一 schema 正确的环境。

## 223 OpenResty server 块

两个新文件放 `/usr/local/openresty/nginx/conf/conf.d/`。**必须是精确 `server_name`**:
这两个域名会被 `conf.d/proxy.iruidong.conf` 的 `server_name *.iruidong.com` 通配块接走 ——
那个通配不是兜底 403,而是 AgentSphere 沙箱预览代理(`→10.10.205.48:3002` + lua 鉴权),
表现为 **HTTP 401**(2026-09-07 实测)。nginx 精确匹配优先于通配,补块即纠正。

```nginx
# studio.iruidong.conf
server {
    listen 443 ssl;
    server_name studio.iruidong.com;
    ssl_certificate      ssl/iruidong.com.crt;      # 通配 *.iruidong.com,复用
    ssl_certificate_key  ssl/iruidong.com.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES128-SHA256:ECDHE-RSA-AES128-SHA256;
    ssl_prefer_server_ciphers on;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 10m;

    include conf.d/snippets/gzip.conf;
    # 维护开关:flag 命中→503;无 flag 时零影响
    include conf.d/snippets/maintenance-html.conf;

    # Studio 有大文件上传(与 studio-web 自身 nginx 的 500m 对齐)
    client_max_body_size 500m;

    location / {
        proxy_pass http://nlb-pvrn3qirunec30qual.cn-beijing.nlb.aliyuncsslb.com:8088;
        # ★ Host 用 NLB 公网 IP(非域名),绕过阿里云未备案域名 ICP 拦截;
        #   浏览器 Origin 透传给后端(CORS 看 Origin,不看 Host)。别改成 $host。
        proxy_set_header Host 123.56.157.71;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        include conf.d/snippets/proxy-ws.conf;
        # ★ Studio 有 SSE 长流(/api/agentux/subscribe),studio-web 自身是 1800s;
        #   边缘不放宽会在中间被切断。platform 块没这条是因为它没有长流。
        include conf.d/snippets/proxy-timeout.conf;
        proxy_buffering off;
    }
}
```

`plaza.iruidong.conf` 同上,仅三处不同:`server_name plaza.iruidong.com`、
`proxy_pass ...:8091`、注释里的服务名。`client_max_body_size 500m` 保留(Plaza 有技能包上传)。

★ `proxy_pass` 用 NLB 的 **DNS 名**而非裸 IP:该 NLB 有两个公网 IP
(`123.56.157.71` / `47.93.119.13`),钉任一个都会在那半边不可用时断掉。

★ 接了维护开关后,`iruidong-maintenance/README.md` 的「拦截范围」表要从 5 个 host 更新到 7 个。

## 上线次序

223 放**最后**:先加 223 会把当前的 401 变成 502(NLB 端口还没接、chart 还没启用),对外都是坏的。

1. `kube-system/tcp-services` 加 `"8088": raytone-prod-aliyun-beijing/raytone-studio-web:80`
   与 `"8091": raytone-prod-aliyun-beijing/skill-plaza:80`;`kube-system/nginx-ingress-lb`
   的 `ports` 补这两个端口。(8088/8091 已实测空闲,现占 8081-8087。)
2. App-of-Apps 先把 `skill-plaza` 与 `raytone-studio-api` 两个 `enabled: false` → `true`,
   首次手动 sync。**顺序必须 `skill-plaza` → `raytone-studio-api` → `raytone-studio-web`**:
   web 的 nginx 用字面量 upstream(`proxy_pass http://raytone-studio-api;` 与
   `http://skill-plaza/avatars/`),启动期解析一次,上游 Service 不存在就 `[emerg]` 退出。
   三者是独立 Application,跨 App 没有 sync-wave 顺序保证。
3. **等 `skill-plaza-secret` 与 `raytone-studio-api-secret` 两个 Secret 出现(chart 的 wave -5)
   后**,创建 Studio↔Plaza 共用凭据:
   ```bash
   python3 scripts/provision-studio-plaza-secret.py \
     --context raytone-prod-aliyun-bj-ack --namespace raytone-prod-aliyun-beijing          # 只检查
   python3 scripts/provision-studio-plaza-secret.py \
     --context ... --namespace ... --apply                                                  # 创建
   ```
   ★★ 这一步的次序是**被脚本强制的**:它读上述两个 Secret 做环境校验,缺任一个就报
   「目标 namespace 缺少 Plaza 或 Studio 原有 Secret,请确认环境」并拒绝执行 ——
   所以**不能在 chart 同步前先建**这个 Secret。
   ⚠️ 因此两个 Deployment 会有一段 `CreateContainerConfigError` 窗口:
   `raytone-studio-api` 与 `skill-plaza` 的 `secretKeyRef` 都**没有** `optional: true`,
   `raytone-studio-plaza` 不存在时 pod 起不来。**这是预期的、响亮的、Secret 一建即自愈** ——
   别当故障回滚。(alembic migrate Job 不引用该 Secret,wave -3 照跑不受影响。)
4. 确认两个 Deployment 起来后,再把 `raytone-studio-web` 改 `true` 并 sync。
5. `codesphere-ops-user-api` 的 ConfigMap 同步后 **`rollout restart`**。
6. 集群内验:migration Job 成功、`/health/live` 与 `/health/ready` 200、web `/healthz` 200、
   `/api/auth/oidc/login` 返回 Broker 授权地址。
7. 加 223 两个 server 块 → `nginx -t` → 备份 → `reload`。
8. 端到端验:OIDC 回调、首次产品开通、套餐与模型列表、真实模型请求在 Billing 产生用量、
   SSE 多轮对话、文件上传、沙箱预览 iframe、Plaza「更多专家/更多技能」跳转。

## 验收判据(别只看探针)

- `raytone-studio-web` 镜像:拆 `dist/assets` `grep platform.iruidong.com`,**必须命中 ≥1**。
  为空说明构建时缺 `.env.public-saas-prod`,而构建本身会成功、CI 也不跑(`ci.yml` 只在
  push 到 `test`/`uat` 触发,`prod` 分支无闸)。
- `skill-plaza`:启动日志应有 `[packs] 灌入 …`,**不应**有 `[packs] seed failed`。
  `runSeeds` 全被 try/catch 兜住,pod Running / ArgoCD Healthy / `/api/health` 200 全绿也可能是残的。
- 沙箱预览:`SANDBOX_PREVIEW_TICKET_SECRET` 与 223 的
  `conf.d/lua/preview_saas_secrets.lua` 必须逐字节相同(现为共享同一把,含 nprod)。
- Studio 出网:studio-api pod 能否连通 `https://platform.iruidong.com/api/.well-known/openid-configuration`。
  不通则登录全挂而探针全绿。
