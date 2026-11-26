# BUG-REFUND-01 不可变历史交付（2026-11-04，本地交付）

> 测试启动器P2及导航P3本轮结果见[test-runner-validation.json](test-runner-validation.json)：inputHeads为开始时提交，processRegression保存修复前/后结果，logSha256固定本轮日志，notRerun明确未重跑的历史验证。该清单不修改旧快照、候选或发布批准。

> 当前职责已移出退款分支，位于独立GitOps交付层；原文中的Billing内路径是历史位置。退款仓只允许自有10项，其他迁移仅作前置检查。当前用法及可信装载入口见本工具根README。

> 当前政策按授权新增目标库绑定的verified-applied-history类型，ingress按已成功历史证据核验，原始功能来源仍未证明。两候选仍未评审；下方blocked是前轮记录。见[新政策及完整历史演练](applied-history-policy.md)。

> ingress来源专项续查：仍未证明合法原始功能来源。新增原始blob/父链、40个PR head、不可达对象及测试/上海RR只读迁移记录证据；没有改catalog、候选、SQL或门禁。详见[专项取证](ingress-provenance-audit.md)及同目录JSON。以下各节测试数字与完整环境快照属于前轮记录，本轮未重跑财务测试，也未解除交付阻塞。

> 最新三项P2续修：来源核验发现一项环境链材料，已设为不可交付。测试/上海实际候选继续阻塞；以下旧候选摘要与旧历史演练结果不代表当前包可执行。正式v2入口现在对本机也强制相同摘要及后证明。详见本文件末节。

本目录只保存候选材料，不是发布批准。本轮环境操作只有强制 RR/READ ONLY 的元数据查询及 Kubernetes GET；没有执行迁移、GRANT、停写、实例切换或业务数据修复。

## 实际取证

- 测试库 PG18.3：264 条迁移尝试；默认包有20处成功历史差异（15种字节不符、5个缺失文件），不只券021。已应用003原始补偿，运行连接角色为 Billing owner，但取证事务强制只读。
- 上海 UAT PG16.13：253条尝试；12处差异（7种字节不符、5个缺失文件），也已应用003。其八函数与相同历史的隔离重建逐字一致。
- 北京生产 PG16.13、美国生产 PG16.11：各205条尝试，已应用部分与默认包无 checksum 差异，但有52个 pending，且八函数存在缺项。读取角色是 runtime；这不是迁移执行权限或 gross 升级批准。
- 香港 UAT：已读取数据库/角色/版本和端点摘要，但完整历史/函数快照的多次输出未完整解析；不据此生成环境包或计划，仍待重新只读取证。
- 实际测试迁移 Job 仍是 `npx prisma migrate deploy`。本轮只在独立 GitOps worktree 完成接线，未推送、未改变该 Job。

完整只读原始证据保存在 `/Users/leozhang/codex/iss-repo/bug-refund-01-migration-evidence-20261104`；无数据库口令。`candidates/*.json` 只含目标摘要、成功历史清单、来源、pending 和函数摘要，状态一律是 candidate，评审和窗口引用为空，迁移后证明未填。

测试库一个清偿证明函数与隔离重建相差两个空行，业务判断相同。其实际摘要仍逐字固定；未去空白、未增加容错白名单。正式评审须同时核对该差异以及同包演练的迁移后摘要。

## 包与计划协议

`billing-migration-delivery.cjs` 从镜像中的默认 Prisma 包和22份原始 SQL 归档生成 staging 包：

1. recipe 固定目标端点摘要、数据库、完整 PG 版本、默认包摘要、成功历史、归档原始来源和最终包摘要。
2. 每个归档项必须已经成功应用，所有默认迁移仍在完整清单里。未知来源、缺失历史、字节差异、重复成功和未解决失败拒绝。
3. v2 plan 还固定 status=reviewed、reviewReference、windowReference、migrationRole、recipe摘要、精确 pending、八个迁移前函数摘要和八个 expectedPostFunctions。
4. 非本机固定测试库的 check/deploy 还要求计划/recipe的原始文件摘要。旧v1仅保留给明确命名的隔离CI路径，不能用于环境。
5. 预检后才启动 Prisma，Prisma自身 advisory lock 不关闭；迁移后重查全部历史/pending、目标/产物和八个函数摘要。摘要与已评审迁移后证明不符即失败，不能继续恢复业务写入。
6. 成功提交部分迁移后，不自动重用旧计划：重新取证、生成候选、演练及评审。已回滚失败尝试保留，禁止手改迁移元数据。已有逐字相同的 staging 包可以供 check/deploy 复用，其他已有目录拒绝覆盖。

`node scripts/billing-migrate-checked.cjs draft` 只读生成候选，需显式设置 `BILLING_MIGRATION_PROFILE_ID`；它不会把现场观察自动批准。正式计划必须由评审补齐迁移后摘要和执行角色证据，不能仅改 status。

目前测试候选包摘要：`1cf0d384cbcc48cdd9737c4e9647e287bb544d7f31922cb84dad2eab0a68fb2b`；上海UAT候选：`b23aa9f5bd0f59ce35a7fb1cce0a5ecac2b2313f59d94baf4fc73a6d5b999826`，两者 pending 均为10项退款/证明迁移，不含003补偿。默认包255项摘要仍为 `6ce0c47e864e8a6c819af5237e767d08a3c903b717e782eb33ae1a0eb673f16a`。代码或SQL更新后必须重新生成候选，不复用这些旧摘要。

## 正式接线与排他窗口（本轮不执行）

独立 GitOps 分支 `codex/refund-migration-delivery` 基于 `88bab768`，五个 Billing Chart 均完成本地接线：默认关闭 migrate；显式启用时需经评审输入。PreSync -5 创建不可变、按输入摘要命名的 ConfigMap，-3 Job 挂载只读输入并在 emptyDir 中生成包，只调用镜像内检查入口。Job backoff=0，失败保留，不自动 resolve；原执行角色 Secret 引用保留，上海UAT migration镜像也跟随 Deployment 的 digest选择。

未来批准窗口可用 `--set-file migrate.checked.planJson=已评审计划文件 --set-file migrate.checked.recipeJson=固定配方文件` 注入；本轮没有设置这些真实环境值。输入为空、candidate、缺窗口、缺迁移后八函数证明或并行启用历史 metadata recovery 时，Helm拒绝渲染。完整应用镜像必须包含新脚本和 `prisma/history`；仅dist/client的 `Dockerfile.patch` 产物不能承担迁移交付。

包装器的数据库事务 advisory lock 使用固定键 `(1130580306,1296648018)`，覆盖复检、Prisma和后检，锁忙立即拒绝，异常后释放，可合法重试。这只是新包装器合作互斥，不能约束旧直连 Prisma，也不等于把预检和 Prisma 自身锁合成原子事务。

因此必须在另行批准的窗口暂停旧 Job/Hook/人工直连和全部余额写入者，确认没有其他迁移会话，只允许固定镜像/包/计划和单一执行者；保持停写直至历史、函数、runtime grants和全部读写实例核验完成。网络中断、进程退出或锁释放不能证明迁移未提交，先只读核对成功/失败/回滚记录再决定恢复。

切换清单必须覆盖 API/OpenAPI、Kafka/Go Writer、回调、过期/欠款/退款释放/投影/渠道Worker、维护CLI和Finance读取实例。009要求旧离线修复执行器一起升级登记顺序。活跃预留不能回滚到旧协议；Admin路由和Finance导出Worker所有权不在本任务授权内。

## 本地验证与剩余门禁

历史重建按照实际 Release-A → 独立 Release-B → 后续历史 SQL 顺序进行。旧00126本来依赖Release-B，不能靠改其字节来让空库通过。003命中夹具只在造数事务还原合成旧损坏状态，真正历史SQL和后续迁移执行时全部触发器启用；现金3.453081恢复为4.452690，只有一条补偿事实。已为该事实增加双端公开查询6个范围的跨月Count/完整金额/raw比较。

三种voucher字节均有受控隔离升级验证；未取全香港现场历史的两个变体只称为本地受控历史，不冒充环境包。已是V2_CONTRACT的历史库再次初始化Release-B按设计拒绝，213/210个迁移后函数保持不变；常规新空库CI初始化与锁失败回滚/重试另有完整验证。

实际测试数字、最终日志和首次失败见 Finance `docs/migration/BUG-REFUND-01.md` 最新节。全部只是本地证据。环境计划仍待评审；香港完整取证、生产52项依赖升级、实际migration/runtime权限、排他窗口、全部实例/维护工具切换、真实V3/渠道/Gateway及18万/60万默认调度容量继续阻塞。未发布、未推送环境/GitOps分支、未修历史数据、未启动SNAP或真实退款。

精确版本补验：测试PG18.3与上海PG16.13历史包各103项严格矩阵通过，日志 `/tmp/refund-delivery-history-final.log`，完整子日志 `/var/folders/wx/75y1_zsd54d5_5c3t6d15v800000gn/T/billing-history-delivery-kabNmX`。此前PG16.15结果保留为额外本地证据。

## 2026-11-04 三项P2续修（仅本地）

- 来源：22份字节保持，21项有冻结功能链证据；ingress 20261030000100来源仍待证，归档只能用于取证。
  catalog门禁拒绝引用它的包；测试/上海真实候选的成功历史、目标、recipe及SQL摘要不改，新增deliveryBlockers。
  生产两候选仍为candidate，52项pending/缺少函数及香港完整快照仍阻塞。本轮不刷新环境快照。
- 正式入口：v2不再因本机固定库名豁免计划/recipe原始摘要和expectedPostFunctions。v1仅保留既有隔离CI用途。
  参考库与待升级库来自同一份本轮拥有的历史；先在参考库演练冻结后证明，再把完整v2输入交给真实CLI。
  参考库只用于DDL和函数定义，不能把克隆的旧数据库绑定当作应用修复权限；财务矩阵在原名目标库运行。
- 失败恢复：本地event trigger在第二项退款DDL注入失败；首项已提交，第二项建表回滚，未解决尝试阻断。
  仅在一次性库通过官方Prisma resolve标记本轮失败尝试回滚，再模拟新的本地评审，成功执行剩余9项。
  旧计划在部分/全部提交后均被拒绝；不直接改迁移记录，不向环境运行此恢复命令。
- 真实环境历史因缺来源不能演练。本轮另建明确标注local-controlled的合成历史（没有该ingress项），
  首先验证原候选仍拒绝，再运行10项完整待执行集及失败恢复。它验证交付机制，不替代真实目标的逐字历史升级。
- 003：实际原始SQL在合成损坏账本命中；新增净现金影响为零的批次/消费事实，覆盖上海7月末两侧及相同时间排序。
  公开getCachedFinanceReportOverview和getFinanceReportDetail使用真实RR/RO，仅数据库时钟与User网络为替身。
  Finance调用公开Service，比较完整Overview、全部detailCounts、明细金额/raw、连续游标和固定批次顺序。
  保留空页后继续翻页及最终零活动范围，不能把有nextCursor的空页当作结束。

实际最终测试数字和日志见Finance BUG-REFUND-01最新节。这里的LOCAL评审/窗口引用只适用于本轮拥有的数据库，
不生成或批准环境计划；正式窗口、旧直连停用、runtime ACL、全部读写实例/维护CLI切换、真实链路和容量仍未执行。
