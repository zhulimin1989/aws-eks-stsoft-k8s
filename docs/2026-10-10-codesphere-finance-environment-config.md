# Finance 多环境 Ops 配置对齐

核验日期：2026-10-10（Asia/Shanghai）

## 范围与结论

本次只准备 `codesphere-finance` 在 nprod、UAT 和生产环境的 Helm/GitOps 配置，不构建镜像、不推送仓库、不触发 ArgoCD、不执行 DDL、不切 Admin 路由，也不切换导出 Worker owner。

- 北京 nprod：保留既有暗部署，补齐 User 内部调用和 Billing RWX 导出卷配置。
- 上海 UAT、香港 UAT、北京生产、美国生产：新增完整 Helm 配置，但 `deployment.enabled=false`，App-of-Apps 也保持 `enabled=false`。
- 所有环境固定 `FINANCE_EXPORT_JOB_WORKER_ENABLED=false`、`FINANCE_EXPORT_JOB_WORKER_OWNER=LEGACY`、`RUIDONG_SERVICE=finance`。
- 所有环境只提供 ClusterIP，不创建 Ingress；Admin 仍走旧 Admin Controller → Admin Service → Billing Service 链路。

因此这批配置是 M8 readiness 输入，不是 M8 生产切换完成证据，生产结论仍为 **NO-GO**。

## 环境矩阵

| 环境 | Spring profile | 命名空间 | 镜像仓库 | User 内部地址 | 共享存储 | 注册状态 |
|---|---|---|---|---|---|---|
| nprod-aws-beijing | `nprod` | `raytone-nprod` | 北京 ECR | `codesphere-ops-user-api.raytone-nprod.../api/internal/user/admin` | 复用 Billing `codesphere-ops-billing-finance-exports`（EFS RWX） | 已注册、既有暗部署 |
| uat-aliyun-shanghai | `uat` | `raytone-uat-aliyun-shanghai` | 上海 ACR | 同命名空间 User Service | 复用 Billing 同名 PVC（NAS RWX） | 双门关闭 |
| uat-aws-hongkong | `uat` | `raytone-uat-aws-hongkong` | 香港 ECR | 同命名空间 User Service | 复用 Billing 同名 PVC（EFS RWX） | 双门关闭 |
| prod-aliyun-beijing | `prod` | `raytone-prod-aliyun-beijing` | 北京 ACR | 同命名空间 User Service | 复用 Billing 同名 PVC（NAS RWX） | 双门关闭 |
| prod-aws-use1 | `prod` | `raytone-prod` | 美国 ECR | `http://codesphere-ops-user-api/api/internal/user/admin` | 复用 Billing 同名 PVC（EFS RWX） | 双门关闭 |

`BILLING_INTERNAL_API_VERSION` 固定为 User 当前接受的 `2026-05-16`。`BILLING_TO_USER_TOKEN` 仅引用 Billing 既有配置源，不复制 token 值。

## 配置来源与约束

1. Admin 数据库和 JWT 继续引用各环境 Admin 的既有配置源；Billing 数据库和 Billing→User token 继续引用 Billing 的既有配置源；Redis 密码引用 Admin Redis Secret。
2. 非生产环境沿用现有 `*-app-secret`；生产环境按当前基线引用 Admin/Billing ConfigMap 与 Billing runtime DB Secret。本次不搬运或打印任何值。生产机密仍位于 ConfigMap 是既有安全债务，不能据此判定生产 GO。
3. `FINANCE_EXPORT_STORAGE_DIR` 与 Billing 的 `storageDirectory` 完全一致。Finance 不创建 PVC，以避免两个 Helm release 争用同一对象的 owner。
4. 导出 `.tmp`、联系人磁盘缓存和最终 CSV 位于同一个 RWX 根目录；`/tmp/finance` 只供 JVM 与非持久查询临时文件使用。
5. 阿里云环境暂时沿用 Admin 的 `REDIS_TLS_REJECT_UNAUTHORIZED=false`。Node 服务使用 `NODE_EXTRA_CA_CERTS`，但 Java/Lettuce 当前没有等价的 PEM trust-store 接线；在生产 GO 前必须补齐 Java 可验证的 CA 信任链并恢复证书校验。
6. 生产环境提供 `/actuator/prometheus` ServiceMonitor 和 monitoring Namespace 入站规则；阈值、通知责任人和正式告警规则仍需在 M8 门禁中单独验收。

## 发布门禁

未获得明确环境发布授权前，不得解除以下任一门禁：

1. 在目标环境构建并推送 Finance 当前授权提交的镜像，回填非空 `image.tag`。
2. 只在目标 Finance chart 中把 `deployment.enabled` 改为 `true`。
3. 只在对应 `aws-eks-workload-apps/<env>/apps/values/raytone.yaml` 中把 `codesphere-finance.enabled` 改为 `true`。
4. 发布后逐项验证 Argo revision、rollout、Pod Ready/重启、双库与 Redis readiness、User 内部调用、RWX 多 Pod 可见性、容量/权限/原子 rename、指标抓取和日志。
5. Admin 路由与 Worker owner 是独立切换项；部署 Finance 不构成这两项授权。

回滚采用 GitOps revert 恢复上一镜像/配置；不得用 `kubectl rollout undo` 绕开期望状态。生产切换还需另行明确回滚责任人、触发阈值和时限。
