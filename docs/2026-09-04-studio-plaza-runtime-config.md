# Studio 的 SaaS Plaza 配置

覆盖 `nprod-aws-beijing`、`uat-aliyun-shanghai`、`uat-aws-hongkong` 的新版
`raytone-studio-web`、`raytone-studio-api` 与 `skill-plaza` Chart。停用的旧
`codesphere-frontend-saas` / `codesphere-saas` Chart 不参与此次接线。

## 配置来源

| 环境 | 浏览器 Plaza 根地址 |
| --- | --- |
| nprod 北京 | `http://43.196.147.233:8091` |
| UAT 上海 | `http://47.117.160.186:8091` |
| UAT 香港 | `https://plaza.codesphere.run` |

- 前端：`raytone-studio-web/values.yaml` 的 `plaza.publicBaseUrl` 渲染为 Nginx
  ConfigMap 的 `runtime-config.js`，挂到 `/usr/share/nginx/html/runtime-config.js`。
  页面在入口模块执行前加载它，追加 `/skills` 或 `/packs`，不追加私有云 `/plaza` 前缀。
  SaaS 生产模式只认此运行时配置；缺失时禁用入口，不退回构建时其他环境的地址。
  `VITE_PLAZA_BASE_URL` 仅作为本地开发（或私有云）的默认值。
  文件使用 `Cache-Control: no-store`；已有 ConfigMap checksum 会在修改后滚动更新 Pod。
- 后端：`raytone-studio-api/values.yaml` 的 `plaza.apiUrl` 通过 ConfigMap 注入
  `PLAZA_API_URL`，默认为同 namespace 的 `http://skill-plaza`，不绕公网。
- 凭据：同 namespace 的独立 Secret `raytone-studio-plaza`，不含数据库等无关凭据，
  不在源码、values、ConfigMap 或浏览器文件里存放 key。

| Secret 字段 | Studio 环境变量 | Plaza 环境变量 |
| --- | --- | --- |
| `partner-key` | `PLAZA_PARTNER_KEY` | — |
| `partner-api-keys` | — | `PARTNER_API_KEYS`（`key:raytone-studio` 格式） |
| `workspace-key` | `PLAZA_WORKSPACE_KEY` | `WORKSPACE_API_KEY` |

## 发布顺序

1. **同步 Chart 前**，在每个目标环境初始化 Secret（显式传入 context 和 namespace）：

   ```bash
   python3 scripts/provision-studio-plaza-secret.py --context <context> --namespace <namespace>
   python3 scripts/provision-studio-plaza-secret.py --context <context> --namespace <namespace> --apply
   ```

   Namespace 分别是 `raytone-nprod`、`raytone-uat-aliyun-shanghai`；香港 namespace
   以该集群 ArgoCD Application 的 destination 为准。脚本默认只检查，`--apply` 才创建。
   它保留原 Plaza 合作方列表，复用已有 Studio / Plaza 的匹配 key；未配置时生成环境独立的
   随机 key。发现冲突会停止，已有共用 Secret 不会被覆盖或轮换，重复运行不改变凭据。
   所有 key 只在内存中组装并经 stdin 写 Kubernetes API，不输出到终端，也不落临时文件。
2. 发布包含 `runtime-config.js` 读取支持的前端镜像，再同步上述三套 Chart。
   后端已有配置读取能力，不需要为此次接线修改业务代码。
3. 验证浏览器的 `/runtime-config.js` 地址和 `no-store` 响应头，以及“更多专家 / 更多技能”
   实际打开的 SaaS Plaza 页面。再通过 Studio 验证目录、解锁及安装流程，不能仅以探针健康判定。

修改公开地址仅需更新 ConfigMap / values 并同步。轮换凭据时，两端必须一致，并重启
`skill-plaza` 与 `raytone-studio-api`；环境变量不会随 Secret 更新自动刷新。
本次改动不自动创建 Secret、不推进镜像版本，也不直接部署集群。

## 本地验证

```bash
python3 scripts/test_studio_plaza_secret.py
# 需要 Helm 3 和 PyYAML；渲染结果中可能含仓库已有 Secret，检查脚本不会输出其值。
python3 scripts/check-studio-plaza-charts.py --helm /path/to/helm
```
