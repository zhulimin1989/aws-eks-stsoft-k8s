# BUG-REFUND-01 ingress 原始来源专项取证（2026-11-04）

> 本文及同名JSON是旧政策下的冻结取证记录，原始功能来源未证明这一事实不变。后续用户已授权目标库绑定的已应用历史核验类型；当前交付政策和本轮完整历史验证以[新政策](applied-history-policy.md)为准，不能沿用下文旧BLOCKED结论代表当前归档准入。原JSON字节及摘要未改。

结论：**仍未证明合法原始功能来源，交付阻塞没有解除。** 本轮只补取证和说明；不改 catalog、候选 recipe/plan、原 SQL、Schema、rollout、迁移元数据或运行代码，不生成可执行环境包。

机器可读证据见同目录 [ingress-provenance-audit.json](ingress-provenance-audit.json)，SHA-256 为
`66d1129bcd5f0008e8e060d8bcf5efea87bb9cfe38c145e2778f3aa672d34f4a`。
该文件是本轮观察快照，不是来源批准、迁移计划或环境验收。

## 范围与分支

- 输入 Billing `0f9f00d20362e5650b9fbf4900d7fe7988ac5869`、Finance `e231107c365f5e704f7ee15b4d9adb11416ef8a0`、GitOps `13343e877412a40b3b7180ce3c385cfe09bfdca4`；三个既有独立 worktree 开始均干净。
- Billing/Finance 复用 `codex/refund-unused-balance`，GitOps 复用 `codex/refund-migration-delivery`。Admin 与原 GitOps main 工作区只读。
- 重新 fetch，没有 merge/rebase/cherry-pick 或切换工作区分支。Billing 原始 gross 功能远端本轮到 `238e1699d0eee5aca054a94e99966125a46efc71`，test 到 `8c19388674b5d78200d789d10060c1ef5c225dec`；这些提交只供检索，没有带回功能分支。
- GitHub SSH22 不稳定时，仅使用现有 github.com 主机密钥别名通过 SSH443读取远端；没有更改全局 SSH 配置。

## 已核对的原始字节与提交

迁移路径：`apps/api/prisma/migrations/20261030000100_billing_usage_ingress/migration.sql`。
原 SQL 共3,486字节，SHA-256：
`750c6f63bb34efdaa711c435bbf71184aca3be018c80c13030d174b53e192408`，Git blob：
`f7de70dea17dce2b9ba4538c80282b3f74573b8c`。归档仍保留这些原字节，仅供已应用历史核验。

| 发现位置 | 完整提交 | 父提交 | 本轮观察 |
| --- | --- | --- | --- |
| UAT/deploy 链 | `5cb2d2de83e88f43d341ea39cbe9c177e0060302` | `7ef787a657f028bc339bc178da4c612b69a6eedd` | 父提交为 UAT 晋级记录；当前 origin/uat、origin/deploy/uat-kafka-supervisor 包含它，父树无此路径 |
| test 链 | `6ecec99bc796d673043639c7a21676b81020ce42` | `ccc8d46a25389a1942966106bfa6b63dbea92e93` | 父提交为 gross 功能晋级 test 的合并；当前 test、origin/test 包含它，父树无此路径 |
| 本任务后建归档 | `384c0b4ed9c0e9e42bb76b9aa75df48886ed7262` | `c93478825111edc85ee61b7201063571525ad503` | 只把同一 blob 加入 prisma/history，不能倒过来证明原始迁移来自功能分支 |

前两提交中 SQL 逐字相同，路径 patch-id 同为 `a4506aa0f01a0ee2a62288ca0b73e69084715ab8`；
整个提交的 patch-id 分别为 `f5685bd92c61704d7da173ce9023871501866f3d` 和
`83da0ce5be57e9632eb7ae5395a54fd5ace575fd`，不同。因此不宣称已证明两者是完整提交的 cherry-pick。
当前 ref 包含关系、单父、相同作者时间和相同字节均不单独证明历史创建分支，也不构成合法来源批准。

## 本轮扩大检索及证据缺口

1. Billing 是非浅克隆，只有 origin 远端；本轮检查335个本地/远端/标签引用及 reflog。
   对全部引用、reflog及40个远端公布的 PR head 执行精确 blob 引入检索，只发现上表三处。
   PR head 提交时间范围为2026-06-04至2026-10-29；不据此推断所有历史 PR 或已删除 ref 都可取得。
2. 初次 fsck 有9个不可达提交；为读取3个缺失 PR head，通过 `--no-write-fetch-head --no-tags` fetch 原对象，不建立目标 ref/分支。
   此后12个不可达提交的完整树均无该 blob。fsck 返回0，无对象损坏诊断。
   未新建分支指向环境提交，也没有重新提交相同 SQL 来制造来源。
3. 按 ISS-RULES 先读历史 INDEX，再定向检索已有本地会话和 BuildBox 记录。
   唯一关联会话的匹配行1813/1814是2026-11-02工具输出引用 UAT 标签，不能证明2026-10-30的原始创建过程；没有复制可能夹带敏感信息的原会话。
4. GitHub Actions 只读 API 请求因 CLI 未登录返回4；未登录、未寻找其他令牌或提权。
   BuildBox 文档中的 `raytone-uat-sh-buildbox` 别名无法解析，现有只读 SSH 尝试返回255。
   **原始 CI/build 回执没有取得**；这不代表当时没有 CI/build。
5. GitOps `82f1c661350dc85373075a00253ac9b5b768c9f6` 在2026-10-30登记了期望标签
   `uat-5cb2d2d-20261030-1836`。配置及标签只能佐证交付引用，不能证明原始功能来源、实际构建完成、镜像 digest 或 rollout。

以上结论限于本轮可取得的对象和记录；不是“原始来源在任何地方都不存在”的证明。

## 新取得的环境只读证据

两次集群命令都显式选择各自 kubeconfig，只查询此迁移的 `_prisma_migrations` 记录和必要数据库/角色/版本信息。
事务均为数据库强制 `REPEATABLE READ` + `READ ONLY`，回读 `read_only=on`；没有查询业务数据、修改权限、执行迁移或复制凭证。

| 目标 | 采集时间（UTC） | PG | 成功完成时间（UTC） | 结果 |
| --- | --- | --- | --- | --- |
| nprod 测试 | 2026-11-04 06:27:49.242 | 18.3 | 2026-10-30 10:41:34.130 | 同名记录成功，未回滚，checksum 与原 SQL 相同 |
| 上海 UAT | 2026-11-04 06:27:47.864 | 16.13 | 2026-10-30 10:46:33.127 | 同名记录成功，未回滚，checksum 与原 SQL 相同 |

这只能确认实际成功历史仍包含此项，**不能删掉它来重建所谓真实升级历史**，也不能用“环境已应用”替代合法来源。
本轮未重取完整历史、八函数、香港、生产依赖或最小 runtime ACL；此前的20/12处差异、生产52项 pending 等仍是旧快照，不能当作本轮新验收。

## 门禁复核与本轮验证

- `node apps/api/scripts/verify-migration-history-sources.cjs --git`：22份归档原字节/清单完整性 PASS，
  `deliveryEligibility=BLOCKED`，唯一 blocked 归档仍为此 ingress；完整性 PASS 不是可交付 PASS。
- 对测试/上海两个原候选仅调用纯 recipe 校验，均在任何 Prisma 调用前报 `DELIVERY_ARCHIVE_PROVENANCE_UNVERIFIED`。
  两个候选文件摘要、recipe、产物摘要和成功历史均未改；仍为 candidate，review/window 为空，expectedPostFunctions 为 null。
  没有 materialize 环境包，不设置 reviewed，不绕过已有 staging 的完整清单推导。
- 对照输入提交，catalog、全部 migration/history SQL、Schema、rollout、生产实现和候选文件保持原字节。
  003仍只限已应用历史，pending补偿/未知来源/摘要漂移等既有拒绝未改。
- 本轮验证日志：`/tmp/refund-ingress-provenance-validation-20261104.log`。
  JSON/原blob/父路径/40个PR对象、双端报告摘要、三仓库文档范围与`git diff --check`均通过；原GitOps main的HEAD和内容未动。
- 本轮是只读取证及文档交付，**未重跑** Billing全量Jest、PG16/18财务矩阵、退款升级、Finance Wrapper、同库报表或Helm50组。
  4787/273跳过、各103、40+造数1、871+287及50组只是前轮日志，不是本轮结果；未取得来源前不开始带迁移的本地演练。

## 维护者所需材料与后续条件

需维护者提供可核验的原始功能仓库对象/原 ref 或 Git bundle、完整父链、分支创建及晋级记录，
将原 SQL 路径、字节和完整提交号串起来；并补原始 CI/build 回执中的源 SHA/ref 与不可变产物关联（不含凭证）。
只有功能分支“现在包含”环境提交、重新建 ref 或重提相同 SQL，都不能补这条证据链。

如果仍不存在符合现行规则的来源，继续 blocked；历史来源治理规则若需变更，必须单独明确授权和评审，
本报告不是规则例外，不增加白名单、不改 checksum/元数据，也不用新 SQL 掩盖来源缺口。

取得合法来源后，另行按任务授权从**含 ingress 的完整真实成功历史**生成 candidate，在匹配 PG 版本的一次性库通过正式v2入口演练、
八函数和全部函数前后证明、部分提交/失败/重新评审恢复及双端财务对账。此前删去此项的 local-controlled 演练不能替代它。

来源解除也不等于可以发布：正式计划评审、香港完整取证、生产依赖、完整镜像/digest、runtime权限、排他窗口、
全部 API/OpenAPI/Kafka/Go/回调/Worker/维护CLI及Finance读实例切换、真实V3/渠道/Gateway和目标容量仍独立待验。
GitOps main本轮读取到 `4d0a498fcb94d1088af138b908f42deb01c8ea24`，不合入仍基于88bab768的本地功能分支；
其 nprod Job 模板仍直连 Prisma，正式包装器接线仍只在本地分支。晋级合并改变产物后必须重新生成候选并演练、评审。

本轮不发布、不推送环境/GitOps分支、不修历史数据、不启动SNAP、不执行真实退款，不自动开展后续任务。
