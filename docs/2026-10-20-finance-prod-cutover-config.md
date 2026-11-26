# 财务报表与财务对账生产切流 GitOps 配置

核验日期：2026-10-20（Asia/Shanghai）

## 范围与状态

本次参考上海 UAT 与香港 UAT 已运行的切流配置，为北京生产和美国生产补齐“财务报表”“财务对账”访问 Spring Finance
所需的 Admin Web 运行时开关和路由。User、Admin、Billing、Finance 的业务代码合并、镜像构建和 tag 更新由本次范围外的
发布负责人完成。

当前变更仅存在于本地 GitOps 工作区，尚未提交、推送、同步 ArgoCD 或部署。生产当前镜像 tag 未修改，因此不得在四个
服务的新生产镜像和数据库前置条件就绪前单独推送本切流配置。

## 本次补齐的配置

北京生产和美国生产的 Admin Web 均增加：

1. `adminWebRuntime.financeReportsReadApiBaseUrl=/api/v2`；
2. `adminWebRuntime.financeReportsExportCreateApiBaseUrl=/api/v2`；
3. 独立的 `runtime-config.js` ConfigMap，只允许 `/api` 或 `/api/v2`；
4. Deployment 挂载 `runtime-config.js`，并以 checksum 触发配置变更后的滚动更新；
5. Nginx 只把 `/api/v2/admin/finance-reports` 及其子路径转发给同命名空间 `codesphere-finance`，其余 `/api` 继续转发
   Node Admin；
6. 美国生产 internal-nginx Ingress 增加 Finance 最长前缀路由；北京生产 Ingress 继续统一进入 Admin Web，由 Pod 内
   Nginx 完成相同分流。

查询和导出创建保持两个独立开关。回滚时可分别改回 `/api`，不需要重新构建 Admin Web 镜像；路由模板继续保留，
但旧 Node 只有在运行时开关指向 `/api` 时接收对应前端请求。

## 已存在且无需重复修改

- 两个生产环境的 `codesphere-finance` Deployment 和 App-of-Apps 注册均已启用。
- Finance 已配置 Admin/Billing 双数据库、Redis、User 内部调用、Billing API 版本和共享导出目录。
- Admin API 已配置 `FINANCE_REPORT_REQUEST_TIMEOUT_MS=30000`。
- Billing 已配置 Overview 30 秒缓存、25 秒计算超时、导出共享目录、heartbeat 和 cleanup batch。
- Finance 继续保持 `FINANCE_EXPORT_JOB_WORKER_ENABLED=false`、`FINANCE_EXPORT_JOB_WORKER_OWNER=LEGACY`；本次不切换
  导出 Worker 或快照生产者所有权。
- 本次不修改任何 token、密码、连接串、数据库 Schema/migration、镜像 tag、资源副本或 HPA。

## 上线前门禁

1. 确认 User、Admin、Billing、Finance 各自 `prod` 分支的准确提交号，由发布负责人构建不可变生产镜像并更新对应 tag。
2. 先完成数据库 migration 的独立审批、执行和验证；GitOps 切流不代表 DDL 授权。
3. 在保持 Node 回滚路径可用的前提下，确认新 Finance Pod Ready，Admin/Billing 双库、Redis、User 内部身份接口和共享
   导出目录均健康。
4. 先验证 `/api/v2/admin/finance-reports/**` 的 Cookie、权限、Overview、Details、筛选、Cursor、金额、上海账期和
   错误语义，再让 Admin Web 使用 `/api/v2`。
5. 美国生产的导出 Worker 保持原 Billing Worker 现有基线和所有权：不修改 Billing 当前开关，Finance 继续保持
   `FINANCE_EXPORT_JOB_WORKER_ENABLED=false`、`FINANCE_EXPORT_JOB_WORKER_OWNER=LEGACY`，本次不做 Worker ownership
   切换，也不为了与其他区域对齐而擅自开启 Worker。若原 Billing Worker 当前关闭，导出任务没有消费者是该环境的
   既有状态；后续如需恢复消费，必须另行取得 Worker 恢复授权并完成运行态验证。
6. Admin 路由、导出 Worker owner、Finance/Node 主读路径和未来快照 producer 是独立门禁，不得捆绑推断授权。

## 建议发布与回滚顺序

1. 更新四个服务镜像 tag，保持 Admin Web 运行时开关仍为 `/api`，完成 ArgoCD revision、rollout、Pod image、Ready、
   重启次数和健康检查验证。
2. 先把 `financeReportsReadApiBaseUrl` 切到 `/api/v2`，验证财务报表和财务对账全部 Tab、筛选、分页和统计。
3. 在导出消费者已确认健康后，再把 `financeReportsExportCreateApiBaseUrl` 切到 `/api/v2`，验证创建、进度、下载和文件
   内容。
4. 异常时优先把相应运行时开关恢复为 `/api` 并通过 GitOps revert 回滚；不得用 `kubectl edit` 或 `rollout undo` 制造
   与 GitOps 期望状态不一致的现场。

当前工作区保存的是最终切流值 `/api/v2`。若按上述分阶段顺序发布，应在首个生产 GitOps 提交中先把两个值改为
`/api`，待暗部署验证通过后再用独立提交逐项切到 `/api/v2`。
