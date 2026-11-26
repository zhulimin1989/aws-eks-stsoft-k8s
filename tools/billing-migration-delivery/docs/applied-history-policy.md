# BUG-REFUND-01 目标库绑定的已应用历史核验（2026-11-04）

本轮用户授权新增 verified-applied-history；单向晋级不变，不合入环境提交或业务代码。新待执行迁移仍由功能分支交付。
此类型只证明指定库已经成功执行的SQL字节，不证明其原始功能来源，也不授予新增执行权限。
原ingress调查报告保留为冻结历史；找不到功能来源不再是此类归档的唯一准入条件。

## 证据与范围

- verified-functional-lineage保留原功能ref/tip、blob及祖先关系校验。
- verified-applied-history固定原SQL提交/路径/字节、目标profile/端点摘要/库名/完整PG版本/执行角色、完整成功基线及摘要、只读采集与成功时间。
- 证据JSON按内容摘要命名；未知来源、缺失/变化/未列出的证据和符号链接仍拒绝。不能只改status批准。

原ingress SHA-256仍为750c6f63bb34efdaa711c435bbf71184aca3be018c80c13030d174b53e192408，来源如实登记环境链5cb2d2de83e88f43d341ea39cbe9c177e0060302。
证据文件：history/evidence/ab7661711560fe636bdd49aee65c2a4eecd1cb20eb27bd53b079b5e2e6d45294.json。
评审引用BUG-REFUND-01-APPLIED-HISTORY-POLICY-20261104仅指本轮归档政策及证据核验，不是环境计划/迁移窗口批准。
证据来自此前测试PG18.3、上海PG16.13完整只读成功清单及11月4日06:27 UTC单项只读记录。本轮没有刷新环境数据库快照。
不适用于香港、生产或其他目标；实际执行前须重新取证，旧快照不能称为本轮环境验收。
证据中的migrationRole固定保存候选的预期执行角色，不宣称已追溯出历史实际执行者，也不代替DDL/runtime ACL验收。

## 不变的门禁

1. recipe必须携带固定证据摘要；profile、端点、库名、PG版本及实际角色逐项匹配。
2. 原成功基线必须逐项保留，不能删除ingress/003或更改checksum。基线后只允许当前功能包原字节的向前迁移增加成功记录。
3. 部分提交后另生成完整候选并评审，旧计划拒绝；原成功基线证据不因合法向前进度失效。
4. recipe必须与实际目标库成功历史相等；任何归档在实际库尚未成功应用即拒绝，不能成为pending。003独立pending拒绝保留。
5. staging必须由默认包及明确归档完整推导；已有目录也校验，不允许删除历史或换目录隐藏漂移。全新安装不能选择既存历史包。
6. v2原始计划/配方摘要、review/window、精确pending、角色、八函数前后证明、迁移后核验、合作锁和Prisma锁均不放宽。
7. 预检和Prisma不是原子事务，合作锁不能约束旧直连。排他窗口、全部读写实例及旧离线CLI切换仍必需。

两份更新候选SQL包摘要保持：
- 测试：1cf0d384cbcc48cdd9737c4e9647e287bb544d7f31922cb84dad2eab0a68fb2b。
- 上海：b23aa9f5bd0f59ce35a7fb1cce0a5ecac2b2313f59d94baf4fc73a6d5b999826。
只更新证据及recipe摘要；status仍candidate、review/window为空、expectedPostFunctions为空，pending仍10项，不含ingress/003。
这不是正式环境计划已可执行；晋级改变产物后必须重建候选、演练与评审。

## 完整历史隔离验证

不再删除ingress。按原Release-A→Release-B→后续SQL重建完整保存历史，003命中/未命中及原字节、全部账本证明保持。
SQL与Prisma resolve仅在本轮ownership标签的一次性数据库运行，正常生成迁移记录，不手工改元数据。
历史重建成功后，仅为日志目录中的运行时副本登记本地目标成功证据，使用同一正式v2代码验证；生产入口没有local绕过参数。
独立参考库先演练固定八函数及全部函数，再固定本地正式计划；覆盖目标/角色/文件/历史错配、Prisma零调用、第二项回滚、首项成功保持及重新评审恢复。
Finance同库公开报表必须先证明原ingress成功checksum和两张表存在，再比较003的Overview、全部Count/金额/raw、排序、上海实际事件月与连续Cursor。
本地owner、合成损坏事实、User网络替身、固定读取时钟不代表真实渠道、Gateway、权限或容量验收。

实际本轮测试、日志、首次失败及复核结果见Finance docs/migration/BUG-REFUND-01.md最新节。
香港/生产依赖取证、正式计划、完整镜像/digest、runtime权限、排他窗口、全部实例/维护CLI切换、真实V3/渠道/Gateway及目标容量继续单列门禁。
本轮不发布、不推送环境/GitOps、不执行环境迁移、历史修复、SNAP或真实退款。

本轮验证清单：同目录applied-history-validation.json，SHA-256=f9cbbd1c7e6da7cfe95a6e9481809fa50576f4f5a88f101e346726e75b10bbb3，包含日志摘要、候选摘要、逐案例和全部函数证明。
