# UAT 代客创建企业账户启用顺序

本分支只准备上海 UAT 配置和安全工具，不修改集群、不发布，也不直接打开创建入口。

## 环境边界

User 的 capabilities 仅在部署配置为 `region=domestic`、`provider=authing`，手机号查询、阿里云企业二要素及企业主体共同保护就绪，并且创建开关开启时返回 `enabled=true`。

- **上海 UAT**：国内版 + Authing，按本文分阶段启用。
- **香港 UAT**：海外版 + Auth0。本功能基于中国营业执照和统一社会信用代码，不支持该平面；不增加执照存储、HMAC 或功能开关配置。

## 本分支准备的关闭态配置

- 复用上海现有私有 OSS 配置，并为 ConfigMap 和 OSS Secret 增加 Deployment checksum。
- User Deployment 引用同 namespace 的 `codesphere-ops-user-api-enterprise-subject` Secret。
- 通过 Downward API 注入 `POD_NAMESPACE`，供历史主体准备脚本核验环境边界。
- 三个开关显式保持关闭：
  - `ENTERPRISE_SUBJECT_CLAIMS_ENABLED=false`
  - `ENTERPRISE_SUBJECT_CLAIMS_READY=false`
  - `ENTERPRISE_ADMIN_CREATION_ENABLED=false`
- 过期临时执照清理开关显式保持 `ENTERPRISE_ADMIN_CLEANUP_ENABLED=false`，待新镜像、迁移和 OSS 验证完成后再开启。
- 香港 UAT 保持原状。

本分支已登记在上海 UAT Build-Box 从远端 `uat` 构建并推送、且经 ACR 清单读取复核的不可变镜像：

- User API：`uat-6fe3e8e-20261015-1350`，源码 `6fe3e8e4c8bcf274c19b5e1007a9471016c4bb0b`，摘要 `sha256:b7498d3facdd683cc3b61b4abb8185c1f6973f0e0437ec8fbc3c140770429224`。
- Admin API：`uat-f749541-20261015-1350`，源码 `f749541fa04a564747d19bbf7878b5f2f2c5304d`，摘要 `sha256:d8849b968f9c0a400484ddbb0bead950d09bfba87d596b9e2a7c592befb983c7`。
- Admin Web：`uat-f749541-20261015-1350`，源码 `f749541fa04a564747d19bbf7878b5f2f2c5304d`，摘要 `sha256:8a213358b056dc99fd089536f5440b92eb54577ae6b6a18b0b05b1c71282c902`。
- Billing API：`uat-6324e4b-20261013-1812`；远端 `uat` 仍为 `6324e4b386461e61be10c0129455fededb3b284d`，现有标签已匹配，本次未重复构建。

镜像已推送但尚未部署；本分支仍未推送或合入 `main`，不会触发 ArgoCD。

## 一、创建上海 UAT 独立 HMAC Secret

上海 UAT 必须使用独立随机密钥，禁止复用 test、生产或其他环境密钥。脚本要求显式 kubeconfig，并校验精确集群地址和 namespace；已有有效密钥只检查、不轮换，任何模式都不会打印密钥值。

```powershell
node scripts/provision-uat-enterprise-subject-key.cjs inspect uat-aliyun-shanghai D:\config\zhanglei-kubeconfig\raytone-uat-shanghai.kubeconfig

# 取得明确的 UAT 集群写入授权后才执行：
node scripts/provision-uat-enterprise-subject-key.cjs create uat-aliyun-shanghai D:\config\zhanglei-kubeconfig\raytone-uat-shanghai.kubeconfig
```

必须先确认 Secret 存在且格式有效，再合入本分支配置；否则 User Pod 会因必需 Secret 不存在而无法启动。

## 二、构建并登记发布镜像

从三仓当前 `uat` 分支构建并登记不可变镜像标签，再更新 GitOps。提交合入前必须确认上述镜像和源码提交仍精确对应：

- User 必须包含共同主体占用、上传/审计/受理/恢复、历史准备入口及全部新迁移。
- Admin API/Web 必须包含代理、权限、创建/记录/结果页及最新页面优化。
- Billing 必须包含主体查询、Owner fencing、资源完整性证明和个人资产保留逻辑。

部署后确认 User 数据库迁移全部成功，三个开关仍为 `false`，旧自助企业流程回归通过。

## 三、登记上海 UAT 历史主体

在上海 User Pod 内使用已注入的数据库、Billing 内部调用、HMAC 和 `POD_NAMESPACE`，运行 `apps/api/scripts/prepare-test-enterprise-subjects.cjs`。脚本保留历史文件名以兼容既有发布工具，但上海只接受：

| environment | namespace | 预期数据库 |
| --- | --- | --- |
| `uat-aliyun-shanghai` | `raytone-uat-aliyun-shanghai` | `ruidong_console` |

使用独立操作 UUID，严格按 `plan -> validate -> reserve -> reserve` 执行：

1. `plan`：只读检查历史数量、保守占用数量和结构问题。
2. `validate`：在主动回滚的事务中证明 claim 和审计可正确写入。
3. 第一次 `reserve`：仅为唯一且未释放的 User 企业认证建立 claim 和系统审计。
4. 第二次 `reserve`：必须全部复用且零新增，证明幂等。

任何结构不完整、主体冲突、数据变化或 Billing 依赖矛盾都应停止启用。

## 四、分阶段开启上海能力

历史登记通过后使用独立提交先设置：

```yaml
ENTERPRISE_SUBJECT_CLAIMS_ENABLED: "true"
ENTERPRISE_SUBJECT_CLAIMS_READY: "true"
ENTERPRISE_ADMIN_CREATION_ENABLED: "false"
ENTERPRISE_ADMIN_CLEANUP_ENABLED: "true"
```

等待 User 全部 Ready，并验证自助申请、改码、转让与代办主体竞争保护。随后再用独立提交设置：

```yaml
ENTERPRISE_ADMIN_CREATION_ENABLED: "true"
```

最终验收：

- 上海 capabilities 返回 `enabled=true`。
- 运营账号拥有 `admin.page.enterprise_accounts.review`，普通权限账号看不到入口。
- 上传执照、手机号选人、企业二要素核验、202 受理、状态查询、原记录恢复和私有执照读取通过。
- Admin→User→Billing 鉴权、User→Billing 鉴权、OSS 和数据库均使用上海 UAT 自身配置。
- 香港 capabilities 保持 `enabled=false`。

## 生产数据导入后的手机号盲索引重建

生产数据导入上海 UAT 后，`users.phone_lookup_key` 仍由生产 HMAC 密钥生成，不能直接用于上海 UAT 的手机号精确查询和 Owner 复核。禁止把生产 HMAC 密钥复制到 UAT；必须在创建入口关闭期间，使用上海 UAT 自身的 `PHONE_LOOKUP_HMAC_KEY` 重建盲索引：

1. 保持 `ENTERPRISE_ADMIN_CREATION_ENABLED=false`，并确认 User 所有 Pod 都已加载关闭态配置。
2. 在一个 User Pod 内运行 `pnpm --filter @codesphere/user-api prisma:reindex-phone-lookup -- --dry-run --expected-namespace raytone-uat-aliyun-shanghai`，记录待重写数量和 plan hash。命令不得输出手机号或密钥。
3. 使用相同的数量和 plan hash 执行 `--apply`。工具会校验 namespace 和关闭态开关，在 SERIALIZABLE 事务中锁定 `users` 表，使用 CAS 更新并在提交前完成全量复核。
4. 再次执行 dry-run，必须得到 `rewrites=0`；随后抽查 Owner 查询及在途代办记录的一致性。
5. 完成历史主体登记及依赖验证后，才能重新打开创建入口。

常规 `prisma:backfill-phone-lookup` 仍保持失败即停的保护语义，不用于密钥变化后的重写。每次重新从生产导入 User 数据后，都必须重复本节流程。

## 回退

先把 `ENTERPRISE_ADMIN_CREATION_ENABLED` 改回 `false` 并等待 User rollout。必要时再关闭共同主体保护两个开关。不要删除或轮换 HMAC Secret，不要释放已登记 claim，不要清理已被受理消费的执照对象，以保证原记录查询和恢复稳定。
