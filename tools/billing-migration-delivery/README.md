# 独立Billing迁移交付层（仅本地）

此目录承接跨功能已应用历史归档和完整包组装，不属于退款功能分支，不建立独立Schema或迁移元数据体系。
Billing Prisma仍是Schema来源；退款分支只允许自有10项pending，其他前置迁移必须先由所属功能交付。

- scripts/build-bundle.cjs生成内容寻址外层代码/历史载荷；不包含业务代码、Schema或待执行SQL。
- scripts/billing-source.cjs通过BILLING_MIGRATION_API_ROOT读取固定Billing镜像/本地源码产物的Prisma与只读/执行范围库。
- scripts/billing-migrate-checked.cjs保留v2来源、历史、目标、角色、精确包/配方、八函数前后证明、合作锁、失败恢复；实际apply由Billing库再次限定10项。
- history保留22份原SQL及目标绑定证据，docs/candidates仍为candidate；旧原始功能来源未证明记录不伪造。
- 正式Job运行Billing可信入口scripts/billing-refund-delivery-entry.cjs，校验plan和deliveryBundleSha256及每个文件字节后才装载此工具；缺失/篡改/未批准/错配时Prisma不启动。
- 五Chart通过不可变PreSync -5 ConfigMap注入原始载荷，-3 Job只读挂载；镜像与应用一致，正式镜像/digest尚待真实构建验证。
- 本地完整历史演练和单元测试通过BILLING_MIGRATION_API_ROOT显式关联退款源码；本地注册证据只放在日志目录中的运行时副本，不修改环境或生产catalog。

仅本地用法（路径为本轮工作区，不连接环境）：

先运行独立于Jest启动器的进程回归，覆盖真实退出码、信号终止、启动失败及临时配置清理：

BILLING_MIGRATION_API_ROOT=/Users/leozhang/codex/iss-repo/codesphere-billing-refund-unused-balance/apps/api node --test tests/test-unit-process.test.cjs

再运行完整交付单元；启动失败、信号终止或无有效退出码均返回非零，正常退出保留原退出码：

BILLING_MIGRATION_API_ROOT=/Users/leozhang/codex/iss-repo/codesphere-billing-refund-unused-balance/apps/api node scripts/test-unit.cjs

同一变量下运行scripts/test-migration-delivery.cjs，只创建带ownership标签的一次性PG/Redis。完整财务矩阵、退款和Finance选项见脚本及Finance最新报告。
核对目标库最新只读快照时，可在隔离演练中设置 `DELIVERY_CASES=nprod` 或 `hit`，并用 `DELIVERY_CANDIDATE_FILE` 指向本机重新生成的候选JSON；该变量只被此测试脚本读取，不改变正式迁移入口，也不能批准候选。若当前Billing基线已经包含逐字相同的ingress SQL，历史来源负向测试按实际归档清单决定是否适用，目标、角色、历史和pending错配仍逐项拒绝。
旧docs中的Billing内路径及上阶段验证结果保留为历史；当前责任边界见Billing docs/runbooks/refund-owned-migrations.md。

本目录只能本地提交，不推送GitOps；不发布、不执行环境迁移/GRANT/数据修复，不切换实例或启动SNAP/真实退款。
