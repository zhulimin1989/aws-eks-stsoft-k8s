# 已应用迁移的原始字节归档

> 当前政策新增verified-applied-history：evidence/*.json固定目标身份、角色、完整成功基线、原字节及只读采集。ingress仍未证明原始功能来源，只允许指定库已应用核验，不能成为pending。旧blocked说明保留为历史，详见docs/migration-delivery/applied-history-policy.md。

此目录不是 Prisma migrations 目录，不能直接执行。`catalog.json` 固定迁移名、SHA-256、原始 Git blob 提交/文件路径及 provenance；SQL 以内容摘要命名，保留原始字节。`verify-migration-history-sources.cjs --git` 在本地逐项核对原始 Git blob，CI 的无参数模式核对所有交付字节和目录清单。

这里的 JSON 不含凭证；`purpose=applied-history-only` 表示目标数据库必须已有同名、同 checksum 的成功记录。交付器只在新的 staging 目录选择对应历史版本，不修改仓库 `prisma/migrations` 或目标 `_prisma_migrations`。

特别是 `20261103000300_voucher_expiry_cash_leg_restore`：归档不授权再次运行。包装器在任何 Prisma 调用之前拒绝未应用的归档项和 pending 补偿。复原该历史的命中/未命中测试只允许在本任务创建、带 ownership 标签的一次性数据库中运行，不能用于环境修数。

原始来源链没有被 merge/rebase/cherry-pick 回功能分支。归档包括早期缺少 lock_timeout 的真实成功版本，这是历史核验材料，不扩大默认 migration 锁检查豁免。全新安装继续使用原功能包，不能选择既存环境历史包。

使用方式、环境证据和仍待评审的候选见 `docs/migration-delivery/README.md` 与迁移预检 runbook。

## 2026-11-04 三项P2续修：来源门禁

本轮扩展取证仍未解除ingress来源阻塞，详情见 `docs/migration-delivery/ingress-provenance-audit.md`。
测试/上海成功记录及同checksum只证明已应用，不证明合法来源；本任务后建的384c0b4归档也不能充当原始来源。

22份原始字节均保留；21项登记冻结的功能链ref/tip及来源可达性证据。单父提交本身不等于功能来源。
`20261030000100_billing_usage_ingress` 只找到 UAT 的5cb2d2d与test的6ecec99，未证明合法原始功能来源，
因此 provenance=blocked。SQL仅作为只读取证材料保留，包装器以 DELIVERY_ARCHIVE_PROVENANCE_UNVERIFIED
拒绝任何引用它的包，不能仅修改计划status解锁。没有把这两个环境提交带回功能分支。

verify脚本的PASS仅表示归档字节/清单完整；输出 deliveryEligibility=BLOCKED 和 blockedArchives，不能当作发布通过。
--git另核对原始blob、单父及冻结功能tip可达性；运行镜像依赖经审查的catalog和镜像摘要，不从现场自动认可来源。
测试/上海保存候选已显式登记deliveryBlockers，原目标/成功历史不删改。若仍无法取得合法来源，继续阻塞，
不得从候选包中偷偷删除该项、改checksum、迁移元数据或改交付目的。
