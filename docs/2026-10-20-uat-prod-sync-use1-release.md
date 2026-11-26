# 2026-10-20 uat → prod 全量同步与海外 prod 发版

## 分支同步

六个仓先把 prod 合进 uat、在 uat 上解冲突，再把 uat 合回 prod；合并后两分支代码一致，均已推送。

| 仓 | uat | prod | 说明 |
|---|---|---|---|
| codesphere-user | `5293cdc` | `33f983c` | 37 个冲突以 uat 为准；prod 独有带入 uat 的只有企业主体治理脚本。**prod 已不含 Authing**（martin `15ff142`），国内切 Logto 前不能部署 user-api / user-web |
| codesphere-admin | `da6c0f3` | `b9b9869` | 1 个测试冲突，保留两侧用例 |
| codesphere-billing | `fed18cd` | `d80509b` | 干净合并；带 3 个 migration（见下） |
| tokenplatform-gateway | `e1eba15` | `4976a5b` | 冲突以 uat 为准；`148d2aa` 已删除的 `rate_limit_cooling` 未带回 |
| raytone-studio-backend | `c2c2c4c` | `9ff08f3` | 干净合并，无 DB 迁移 |
| raytone-studio-frontend | `bd8247a` | `fc5168e` | 干净合并 |

codesphere-alerting、skill-plaza-standalone、tokenplatform-publisher、tokenplatform-rawbody-consumer 的 uat 无领先提交，未处理。

## 镜像

两台生产构建机均已构建推送 9 个镜像（不带 `--deploy`）：

| 服务 | use1 | 国内 prod |
|---|---|---|
| user-api / user-web | `prod-33f983c-20261020-2215` | `prod-33f983c-20261020-2230` / `-2233` |
| admin-api / admin-web | `prod-b9b9869-20261020-2215` | `prod-b9b9869-20261020-2233` / `-2234` |
| billing-api / billing-openapi | `prod-d80509b-20261020-2215` | `prod-d80509b-20261020-2234` / `-2237` |
| gateway | `prod-4976a5b-20261020-2215` | `prod-4976a5b-20261020-2237` |
| studio-api / studio-web | `prod-9ff08f3-20261020-2215` / `prod-fc5168e-20261020-2215` | `prod-9ff08f3-20261020-2238` / `prod-fc5168e-20261020-2239` |

## 海外 prod（use1）发版

| 提交 | 内容 | 结果 |
|---|---|---|
| `2781a792` | billing-api 换镜像 + `migrate.enabled: true`（同一笔） | migrate Job 成功：`20261013000100_finance_export_job_leases`、`20261019000100_enterprise_absorb_proof_schema_evolution`、`20261019000200_finance_token_usage_product_created_index`（CONCURRENTLY，use1 表 185 MB，0.78 s，索引 valid）；runtime-grant 成功 |
| `24335b7d` | `migrate.enabled: false` + billing-openapi 换镜像 | openapi 在迁移之后上线 |
| `03278b45` | user-api/web、admin-api/web、studio-api/web | user / admin 各一个公告 migration 自动执行并落库 |
| `444e39d6` | gateway | 行为变化：上游 429 直接透传，不再写/读本地 key 冷却 |

全部 Synced / Healthy，新 Pod 无重启、无 error 日志。回滚：把对应 `values.yaml` 的 tag 改回原值（billing 三个迁移为加列 / 加索引 / 替换函数，兼容旧版本）。

## 国内 prod 待办

- user-api / user-web 须与国内 Logto 切换同批上线（新镜像无 Authing），见 `auth0-migrate-to-logto/PROD-ROLLOUT-CN.md`。
- billing 国内发版自动执行 migrate；`token_usage_product_created_index` 在国内大表上执行时间长，需先评估（参见 ArgoCD 中断长时间 CONCURRENTLY 迁移的事故记录）。
