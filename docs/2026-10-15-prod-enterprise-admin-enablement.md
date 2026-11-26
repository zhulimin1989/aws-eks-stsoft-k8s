# 生产代客创建企业账户启用准备

本地 GitOps 变更只准备国内生产关闭态配置，不提交、不推送、不同步 ArgoCD，也不操作生产集群。真正发布必须另行执行本文门槛。

## 环境边界

User 的 capabilities 仅在 `region=domestic`、`provider=authing`、手机号查找、阿里云企业二要素、企业主体共同保护及创建开关全部就绪时返回 `enabled=true`。

- **北京生产**：国内版 + Authing，按本文分阶段启用。
- **美国生产**：海外版 + Auth0，不支持中国营业执照和统一社会信用代码；不增加执照存储、USCC HMAC 或创建开关。

Admin 和 Billing 国内生产已经具有同 namespace 的服务地址及匹配的内部调用令牌。新功能新增的环境门槛均由 User 持有；Admin 和 Billing 本批无需新增功能开关。

## 本地准备的关闭态配置

- 复用北京生产现有私有 OSS 桶、地域、endpoint、前缀和凭据。
- 为 User ConfigMap 和 OSS Secret 增加 Deployment checksum，后续 GitOps 配置变更会形成明确 rollout。
- User Deployment 引用同 namespace 的 `codesphere-ops-user-api-enterprise-subject` Secret。
- 通过 Downward API 注入 `POD_NAMESPACE`，供历史主体准备脚本核验生产环境边界。
- 北京与 AWS 美东生产 Billing Chart 已补齐企业月账单汇总 CronJob：每 15 分钟刷新当前北京月，每天北京时间 00:05 定格并补齐已闭月；Cron Pod 禁用 ServiceAccount token，并分别使用对应区域镜像地址。该配置仍只在本地，尚未创建任何 CronJob。
- 两套生产显式配置 Admin 财务报表请求超时 30 秒、Billing 汇总缓存 30 秒和计算预算 25 秒，并将 Publisher 账户身份迁移模式固定为关闭；这些值与最终 prod 代码默认值及 UAT 配置一致。
- 四个开关显式保持关闭：
  - `ENTERPRISE_SUBJECT_CLAIMS_ENABLED=false`
  - `ENTERPRISE_SUBJECT_CLAIMS_READY=false`
  - `ENTERPRISE_ADMIN_CREATION_ENABLED=false`
  - `ENTERPRISE_ADMIN_CLEANUP_ENABLED=false`

## 已准备但未发布的北京镜像

| 组件 | 精确源码 SHA | 候选标签 | Registry digest |
| --- | --- | --- | --- |
| User API | `fa8de2267995f1a224693e3520fecf94b1cb5375` | `prod-fa8de22-20261015-2143` | `sha256:d1f98949fda8446bf1e64b2ac1af2c90b3bf463a5812fa4d21c86de9d56c7d6e` |
| User Web | `fa8de2267995f1a224693e3520fecf94b1cb5375` | `prod-fa8de22-20261015-2144` | `sha256:946d1748d42294a63f5f349b207c875a83cab2618043595b082df3a39d751d65` |
| Admin API | `78f1604188a941182cd9322191292a426997e793` | `prod-78f1604-20261015-2144` | `sha256:c5f6f7811f8a76f1106daccada3ad7c8f0ce71f1b384218f3e995cef3bdb4a1d` |
| Admin Web | `78f1604188a941182cd9322191292a426997e793` | `prod-78f1604-20261015-2144` | `sha256:01827acebb0162ca64f803e3dbab01ad6beb5967e6f3e687640400588b30f003` |
| Billing API | `455fa0ffd1e408cc811ba1bc4e23f08123ae53d7` | `prod-455fa0f-20261015-2145` | `sha256:2abedfca126b74ebc08839b248047f7c7dc208dcbf4b3fd7c6cb030fdcfbc0fb` |
| Billing OpenAPI | `455fa0ffd1e408cc811ba1bc4e23f08123ae53d7` | `prod-455fa0f-20261015-2147` | `sha256:506079c22f3b7459ff63c64495ecda5620a1b6f00c98fce49bc1dff6e634af63` |

这些标签目前只写在本地 GitOps 工作区，没有提交或推送。六个镜像均从三个远端 `prod` 的精确 SHA 构建并推送；User API 包含受保护迁移入口和生产历史主体登记入口。构建命令未使用 `--deploy`。

## 已准备但未发布的 AWS 美东镜像

| 组件 | 精确源码 SHA | 候选标签 | Registry digest |
| --- | --- | --- | --- |
| User API | `fa8de2267995f1a224693e3520fecf94b1cb5375` | `prod-fa8de22-20261015-2208` | `sha256:4690646e7c0dc74779bbd82168041ea799be9bc7b88a245bd70fbf60a7844fa2` |
| User Web | `fa8de2267995f1a224693e3520fecf94b1cb5375` | `prod-fa8de22-20261015-2208` | `sha256:72de9ce381951d1568617ec8f24321bf4d4fa36aa86b026709b63dbef1e8f4ae` |
| Admin API | `78f1604188a941182cd9322191292a426997e793` | `prod-78f1604-20261015-2208` | `sha256:9769a4c20b54b7b9add04fbad0b5e05916d06a1c1ceec7ad54fe827b401eb9d1` |
| Admin Web | `78f1604188a941182cd9322191292a426997e793` | `prod-78f1604-20261015-2208` | `sha256:4beba6138d085ff41bacd70593a35573e54701b75e5b748d060d7c17a5dd7056` |
| Billing API | `455fa0ffd1e408cc811ba1bc4e23f08123ae53d7` | `prod-455fa0f-20261015-2208` | `sha256:a63213e3862a7d2e25fc05a37c8522bb5ccc63126eb925e84f94388ba0d338d6` |
| Billing OpenAPI | `455fa0ffd1e408cc811ba1bc4e23f08123ae53d7` | `prod-455fa0f-20261015-2208` | `sha256:9438b0528ae4d61f68e923f36aa6e03ade0094516f9c59ae2a2a74b8ffadbbf1` |

AWS Build-Box 从构建前后均未漂移的三个远端 `prod` 精确 SHA 构建并推送六个镜像；构建脚本退出码为 0。随后使用 Docker registry manifest 查询逐项确认上述 ECR digest。标签只更新到本地 GitOps 草稿，未提交、未推送、未同步 ArgoCD。

## 当前离线验证证据

- User 开发提交 `f8de2f09e68bcb459fd38981f17528cf7f0235bd` 及审计绑定修复提交 `5623bf7cedacc14bf8ecea0f450ee554d0846476` 已推送；User prod 最终提交为 `fa8de2267995f1a224693e3520fecf94b1cb5375`。构建前重新拉取后，Admin prod 已前进到 `78f1604188a941182cd9322191292a426997e793`，Billing prod 已前进到 `455fa0ffd1e408cc811ba1bc4e23f08123ae53d7`；六个候选镜像均从这些最终远端 SHA 构建。
- User API 单元回归 73 个 suite、936 个 test 通过，类型检查、DB boundary、37 个迁移的 lock-timeout 根检查、构建入口及 diff 检查通过；依赖真实外部设施的 11 个 suite 保持跳过。
- 专属本地 PostgreSQL 空库实际执行 37 个迁移；本地 Billing HTTP 桩下完成生产入口 `plan/validate/reserve/reserve`。缺 namespace 被拒绝，锁竞争约 6.7 秒失败且无写入，validate 的 claim/审计全部回滚，首次 reserve 为 1 新增/0 复用，同一输入重放为 0 新增/1 复用。
- 北京 Build-Box 从三个精确 prod SHA 构建并推送六个镜像；重新从 ACR 拉取后逐项确认上表 tag 和 registry digest。User API 的受保护脚本已在同一源码 SHA 的镜像中验证存在，缺生产运行上下文时入口返回 1。构建脚本在输出“6 images push complete”并完成本地缓存清理后因既有清理 trap 返回 1，不影响已独立确认的 ACR 产物；未使用自动部署参数。
- 六个北京生产 Chart 的 `helm lint` 和 `helm template` 全部通过；渲染结果使用上表标签，User migration Job 与 Deployment initContainer 均调用 `pnpm prisma:migrate:deploy`，四个功能开关均为 `false`。

GitOps 已于 2026-10-15 重新拉取并快进到当时最新 `origin/main`：`4331bf151aa5428f676d9d3afc832930e71facbe`；该远端提交仅更新上海 UAT Billing，与本批北京生产草案无重叠。发布窗口开始前仍须再次 fetch 并确认 `main` 无新漂移，再复验这些本地变更；当前草案未提交、未推送。

## 发布前门槛

1. 发布窗口开始后先分别拉取 User、Admin、Billing 的远端 `prod`，将最新 SHA 与本文候选 SHA 比较，并逐条审查期间新增提交及其生产影响。只要任一 `prod` 已前进，就不得继续使用本文中该服务的旧候选镜像；必须从新的精确 SHA 重建其全部生产镜像，重新记录标签和 registry digest，并重跑该服务构建、回归及对应 Chart 校验。GitOps 只登记最终确认存在且与远端 `prod` 精确对应的镜像。
2. 先用只读模式核对独立 USCC HMAC Secret。获得生产集群写入授权后才可创建，已有有效 Secret 只复用、不轮换，任何模式都不输出密钥：

   ```powershell
   node scripts/provision-prod-enterprise-subject-key.cjs inspect prod-aliyun-beijing D:\config\zhanglei-kubeconfig\raytone-prod-beijing.kubeconfig

   # 获得生产写入授权后才执行
   node scripts/provision-prod-enterprise-subject-key.cjs create prod-aliyun-beijing D:\config\zhanglei-kubeconfig\raytone-prod-beijing.kubeconfig
   ```

3. 先发布四个开关全为 `false` 的 User/Admin/Billing 镜像和配置。确认 User 全部迁移成功、三个服务 Ready、旧自助企业流程正常。
4. 在创建入口关闭期间，对 User 生产库执行只读主体扫描；冲突、缺代码、历史多活申请、Billing 归属矛盾全部进入人工清单，不自动选胜者。
5. 使用生产独立 USCC HMAC，在一个 User Pod 内通过 `prepare-prod-enterprise-subjects.cjs` 按 `plan -> validate -> reserve -> reserve` 登记历史主体；第二次 reserve 必须使用原操作 UUID 和原计划指纹，且结果为零新增、全部复用。
该入口已在 User `prod` 的 `fa8de2267995f1a224693e3520fecf94b1cb5375` 实现，强制校验 `prod-aliyun-beijing`、`raytone-prod-aliyun-beijing`、`ruidong_console`、production runtime、固定操作 UUID 和环境注入的独立 HMAC；复用操作 UUID 时还必须与原主体、核验记录、Owner、用途和变更单完全一致。`validate` 强制事务回滚；`reserve` 还要求计划 SHA、获批变更单和授权短语。重复、释放、结构异常或 Billing 证据不完整会阻断整批，不自动选 Owner 或修复关系。test/UAT 脚本仍禁止用于生产。
6. 核对现有 `PHONE_LOOKUP_HMAC_KEY` 与生产 `users.phone_lookup_key` 一致。生产数据库没有跨环境导入时不得重写；发现不一致先保持创建入口关闭并另立迁移方案。
7. 验证 Admin→User、User→Billing、Billing→User 的内部鉴权，Billing 主体查询与资源完整性证明，以及 OSS 私有读写删。

## 历史登记执行模板（仅在获批生产窗口使用）

以下内容只作为待执行模板保存，当前没有运行。`<OPERATION_UUID>` 在 `plan/validate/reserve/reserve` 四次调用中保持不变；`<PLAN_SHA256>` 必须来自本次 `plan` 输出；`<CHANGE_TICKET>` 必须替换为已批准的生产变更单。JSON 文件放在受控临时目录，执行结束立即删除，不写入任何 Secret：

```json
{"mode":"plan","environment":"prod-aliyun-beijing","namespace":"raytone-prod-aliyun-beijing","confirmDatabase":"ruidong_console","operationId":"<OPERATION_UUID>"}
```

```json
{"mode":"validate","environment":"prod-aliyun-beijing","namespace":"raytone-prod-aliyun-beijing","confirmDatabase":"ruidong_console","operationId":"<OPERATION_UUID>","expectedPlanSha256":"<PLAN_SHA256>"}
```

```json
{"mode":"reserve","environment":"prod-aliyun-beijing","namespace":"raytone-prod-aliyun-beijing","confirmDatabase":"ruidong_console","operationId":"<OPERATION_UUID>","expectedPlanSha256":"<PLAN_SHA256>","authorization":{"approved":true,"phrase":"AUTHORIZE_PRODUCTION_ENTERPRISE_SUBJECT_RESERVATION","changeTicket":"<CHANGE_TICKET>"}}
```

在指定 User Pod 内以标准输入调用 `node scripts/prepare-prod-enterprise-subjects.cjs`。每一步先归档脱敏 JSON 结果再进入下一步：`plan` 必须 `complete=true`、`manualReview=0`、`findingKinds=[]`；`validate` 必须 `rolledBack=true`，并在数据库复核 claim 和审计未变化；首次 `reserve` 的 `inserted + reused` 必须等于 subjects；第二次使用完全相同的 reserve 输入必须 `inserted=0` 且 `reused=subjects`。任一条件不满足立即停止，保持所有功能开关关闭。

## 分阶段开启

历史登记和依赖验证通过后，先用独立 GitOps 提交设置：

```yaml
ENTERPRISE_SUBJECT_CLAIMS_ENABLED: "true"
ENTERPRISE_SUBJECT_CLAIMS_READY: "true"
ENTERPRISE_ADMIN_CREATION_ENABLED: "false"
ENTERPRISE_ADMIN_CLEANUP_ENABLED: "true"
```

等待 User rollout 完成，验证自助申请、改码、转让、作废及代办竞争保护。随后再用另一个独立提交把 `ENTERPRISE_ADMIN_CREATION_ENABLED` 设置为 `true`。

最终验收至少覆盖 capabilities、review 权限隔离、手机号选人、企业二要素、执照上传、202 受理、状态查询、代办记录、原资源恢复和私有执照读取。只有 User、Tenant、Billing account、企业资源和 Owner 归属全部核实完整时才能显示创建成功。

## 回退

先把 `ENTERPRISE_ADMIN_CREATION_ENABLED` 恢复为 `false` 并等待 User rollout。必要时再关闭共同主体保护两个开关。不要删除或轮换 HMAC Secret，不要释放已登记 claim，不要清理已消费执照对象；原记录查询和受控恢复需要这些稳定资源。
