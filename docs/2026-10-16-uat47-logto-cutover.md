# 47 上海 UAT：Logto 登录切换

本次只发布 `raytone-uat-aliyun-shanghai`。门户入口为 `http://47.117.160.186:8082`。

## 发布来源

三个业务仓均从各自 UAT 基线整合，验证后快进到 `uat`，没有覆盖其他分支历史：

| 仓库 | 发布提交 | 主要内容 |
| --- | --- | --- |
| codesphere-user | `bb639f0` | 国内改用 Logto，保留海外登录；验证码用途隔离、应用权限检查、账号迁移安全检查；合并国内和海外密码重置的路由注册 |
| codesphere-admin | `0a11690` | 国内配置使用 Logto，移除 Authing OAuth 配置 |
| codesphere-billing | `b0687fc` | 国内部署快照兼容 Logto，保留海外默认身份源 |

部署清单提交：`6737f4ddef5c622a49c28f9e96f0e112ed18edb4`。

| 服务 | 镜像 tag |
| --- | --- |
| user-api / user-web | `uat-logto47-bb639f0-20261016-2340` |
| admin-api / admin-web | `uat-logto47-0a11690-20261016-2331` |
| billing-api / billing-openapi | `uat-logto47-b0687fc-20261016-2331` |

镜像均从上海构建机推送至上海 UAT ACR。六个 Deployment 均完成替换，各有两个就绪实例；运行镜像摘要与构建推送结果一致。六个 ArgoCD Application 均为 `Synced / Healthy`。

## 身份服务和配置

- 复用 47 UAT 现有独立 Logto 1.41.0，认证入口 `https://auth-uat.iruidong.com`，管理入口 `https://auth-admin-uat.iruidong.com`。
- 为门户单独创建 `raytone-uat` 应用、后端 M2M 应用和 `raytone-uat-user` 用户角色。
- 门户应用开启访问控制，允许该用户角色访问；该角色设为新用户默认角色。没有把门户权限设为固定用户 ID 白名单。
- 登记回调 `http://47.117.160.186:8082/auth-callback/logto`。
- 短信和邮件连接器使用已配置的服务商参数。没有覆盖原 UAT 管理后台应用、钉钉连接器或全局登录体验。
- 用户 API 通过专用 Secret `codesphere-ops-user-api-logto` 注入应用及 M2M 凭据；ConfigMap 设置 `AUTH_IDP=logto`、国内区域和短信开关。
- 从清单和在线业务 Secret 清除旧 `AUTHING_*` 凭据，并再次滚动用户 API，确认进程中不存在旧身份源变量。
- SaaS SSO Broker 的客户端密钥与切换前完全一致。
- 通过 AdminService 的正常配置更新逻辑发布部署快照 v3。用户服务、计费服务均已确认 v3，同步状态为 `synced`；没有跨业务库写入。

机密没有记录在本文。切换前已备份 UAT Logto 数据库和相关配置；身份库备份位于原服务主机 `/opt/admin-auth-uat/backups/before-portal47-20261016.dump`。

## Authing 用户迁移

来源为用户提供的 UAT Authing 导出表，共 29 条。手机号、邮箱和用户名按规范化后的精确值核对，未使用其他环境的用户列表。

- 29 条均已迁入或复用对应 Logto 账号，并分配门户用户角色；其中 28 个新建，1 个复用。
- 24 条匹配既有业务用户，保留原业务用户 ID；另外 5 条没有对应业务用户，未为其伪造 `legacyUserId` 或预建重复业务账号。
- Excel 第 7 行只有用户名，没有手机号和邮箱：已按用户名迁入，当前门户登录前仍需要补联系方式。
- Excel 第 30 行手机号匹配、邮箱不同：迁入匹配手机号，暂不将来源邮箱写入 Logto，也未覆盖业务库原邮箱。首次以手机号登录仍按原业务用户关联。
- 两条数字用户名与其手机号相同，按手机号迁移，不强行写入不符合 Logto 用户名规则的别名。
- 不迁移 Authing 密码，不批量修改业务密码。新导入账号需要通过验证码登录或重设密码。
- 导入过程不修改 user/admin/billing 的业务记录。用于真实登录验证的一次性测试账号另行创建，验证后已停用其业务账号并删除其 Logto 账号。

逐行映射、冲突检查、导入结果和验证记录保存在操作者本机权限受限目录，未将联系方式或用户清单提交到 Git。

## 验证结果

- 用户 API 认证相关 7 个测试套件、193 项通过；用户前端定向测试 18 项通过，前后端类型检查及构建通过。
- 管理端定向测试 18 项通过；计费配置定向测试 40 项通过，均通过类型检查。这不代表执行并通过了所有计费业务测试。
- `/api/auth/config` 返回 v3、`provider=logto`、国内区域、CNY、正确的 UAT App ID 和启用的短信开关。
- 使用独立浏览器上下文从真实门户表单完成密码登录，进入 `/activity`；个人资料、会话刷新均返回 200，浏览器没有 JavaScript 异常。
- Cookie 为 httpOnly；当前公网入口为 HTTP，Cookie 不设置 Secure，与环境配置一致。
- 错误密码返回 400；移除测试账号的门户角色后，登录和会话刷新都返回 403。
- 已迁入但没有 Logto 密码的账号返回 409 / `PASSWORD_MIGRATION_REQUIRED`。
- 登出成功，随后个人资料接口返回 401。
- SaaS SSO discovery 返回 200。

未验证真实手机或邮箱的验证码接收；连接器配置成功不能代替验证码收发验收。第 7 行补联系方式、第 30 行邮箱归属复核仍需业务处理。
