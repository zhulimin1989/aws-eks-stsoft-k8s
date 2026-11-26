# rawbody 链路恢复上线 — 根因分析与遗留问题

- 日期:2026-08-06
- 范围:`prod-aws-use1`(海外)、`prod-aliyun-beijing`(国内)
- 涉及组件:`tokenplatform-rawbody-consumer`、`gateway`、AliKafka / MSK、ACR 免密拉取、ACK 节点池
- 结论:恢复上线已完成,链路两端打通并有新数据入库;过程中暴露 6 个既存问题,4 个已修、2 个需改业务代码。

---

## 1. 事实时间线

所有时间为北京时间(+08)。数据列均为实测,不是推断。

| 时间 | 事件 | 证据 |
|---|---|---|
| 2026-05-24 | gateway 引入 AND 门:`EffectiveRawBodyCaptureEnabled() = RawBodyEventEnabled && RawBodyCaptureEnabled` | `tokenplatform-gateway` commit `b778f54`;`internal/infra/config.go:318` |
| 2026-06-02 | 海外 `raw_body_events` 最早 `external_ref` 行 | `min(captured_at)` on `payload_storage='external_ref'` |
| 2026-06-17 05:43 | ACR 免密组件的 SA / ClusterRole 建立(后续组件本体消失) | `sa/aliyun-acr-credential-helper`、`clusterrole/system:aliyun-acr-credential-helper` |
| 2026-06-18 22:25 | 国内 `raw_body_events` 最早行 | `min(captured_at)` |
| **2026-07-21** | **关闭两个 prod 的 gateway raw-body 生产端总闸** | `675b192c` prod-use1 / `ab2818fc` prod-bj,`CAPTURE/EVENT_ENABLED: "true" → "false"` |
| 2026-07-21 16:58 | 国内 `raw_body_events` 最后一行(海外 16:53) | `max(captured_at)` |
| 2026-07-27 05:09 | `logging` ns 的 ACR pull secret 创建 | secret `creationTimestamp` |
| **2026-07-30** | **停掉 consumer 服务(两个 prod)**,判定依据"已下线、空转(KEDA 0/1k、无消费、0 日志)" | `a73e4b2`(aws-eks-workload-apps) |
| 2026-07-30 16:20 | 国内 `request_events` 最后一行 | `max(occurred_at)` |
| 2026-07-31 02:32 | 有人手工 `kubectl apply` 了 `monitoring` ns 的 ACR pull secret(内含 1 小时有效期的 STS 临时令牌) | secret 的 `last-applied-configuration` 注解 + 解码后的 `{"type":"sts","time":...}` |
| 2026-08-06 20:22 | consumer 在两个 prod 恢复(`enabled: true`) | `197230e` |
| 2026-08-06 20:27 | 海外 gateway 开生产端总闸 | `d18264c6` |
| 2026-08-06 20:39 | 国内 gateway 开生产端总闸 | `fd8235c2` |
| 2026-08-06 20:45 | 国内内联上限 4 KiB → 256 KiB | `f811da5b` |
| 2026-08-06 20:52 | 新增按量付费节点池(pod 槽位 92 → 138) | `npceef7b85c1d048c49b91dc5260be9840` |
| 2026-08-06 21:0x | 两个 prod 的 KEDA `maxReplicas` → 24 | `a8d85bab`(国内)/ `3bffa1e9`(海外) |

**两条流水线断点不同的原因**:7-21 停的是**生产端**(网关不发),7-30 停的是**消费端**(服务下线)。作用在链路两端的两个独立动作,所以 `raw_body_events` 断在 7-21、`request_events` 断在 7-30。

---

## 2. 根因

### RC-1 生产端与消费端是两个独立开关,且生产端本身是 AND 门

`gw.raw_body` 要有数据,需要同时满足三件事:consumer 在跑、`GATEWAY_RAW_BODY_EVENT_ENABLED=true`、`GATEWAY_RAW_BODY_CAPTURE_ENABLED=true`。

```go
// tokenplatform-gateway internal/infra/config.go:318
func (c EventsConfig) EffectiveRawBodyCaptureEnabled() bool {
	return c.RawBodyEventEnabled && c.RawBodyCaptureEnabled
}
```

`RawBodyEventEnabled` 全仓只有三处引用:字段定义、env 解析、上面这个 AND。**没有"只发元数据不发 body"的分支** —— 只开 `EVENT` 一个,capture hook 不挂载,一条事件都不会发出。

两个 prod 运行的镜像都包含这个 AND 门:

```
git merge-base --is-ancestor b778f54 5f9ee8b  → 包含   (use1  gateway prod-5f9ee8b-20260715-1307)
git merge-base --is-ancestor b778f54 7cb2ea0  → 包含   (国内 gateway prod-7cb2ea0-20260707-2242)
```

**排查踩过的坑**:`git log -S "GATEWAY_RAW_BODY_EVENT_ENABLED"` 只比较字符串出现次数,改值(`false` ↔ `true`)抓不到,必须搜带值的字面量 `-S 'GATEWAY_RAW_BODY_EVENT_ENABLED: "true"'` 才能查出 7-21 那次关闸。

### RC-2 一个服务三条流水线,但只用其中一条的指标做停服决策

`tokenplatform-rawbody-consumer` 同时消费三个 topic:

```yaml
Pipeline: RawBody       topic: gw.raw_body              group_id: rawbody-ingest
Pipeline: RequestEvent  topic: gateway.request_events   group_id: request-event-ingest
Pipeline: OpsEvent      topic: gateway.ops_events       group_id: ops-event-ingest
```

而 KEDA ScaledObject **只监控第一条**:

```yaml
triggers:
  - type: kafka
    metadata:
      consumerGroup: rawbody-ingest
      topic: gw.raw_body        # 另外两条完全不在伸缩视野内
```

7-30 判"空转"用的就是这条 trigger 的 `0/1k`。raw_body 确实是空转的(生产端 7-21 已关,9 天无人生产),但 `request_events` 当时满负荷在跑:

```
7-27  2,105 条    7-28  29,774 条    7-29  27,448 条    7-30  21,832 条
```

后果:`gateway.request_events` 连续 7 天处于**零消费者**状态(全实例仅 4 个消费组,该 topic 只有 `request-event-ingest` 一个订阅者,无冗余)。服务命名只体现三条中的一条,也放大了误判概率。

计费链路未受影响 —— billing 走独立 topic + 独立消费组(`gateway.usage_events` / `billing-ledger-v1`)。

### RC-3 外部存储上传链路从未成功执行过(海外也一样)

海外配置齐全却 0 对象:

```
桶 raytone-gateway-rawbody-prod   CreationDate 2026-05-26(窗口期之前就存在)
IRSA raytonelab-prod-use1-gateway-irsa → policy raytone-gateway-rawbody-s3-prod
     PutObject / GetObject / DeleteObject on  arn:aws:s3:::raytone-gateway-rawbody-prod/*
configmap 里桶名自 6-25 目录规范化提交起一直带着
gateway 启动日志:raw body external store: s3 bucket=... workers=4 put_timeout=5
实测:external_ref 3,912,660 行(6-02 ~ 7-21)、payload_uri 全为 NULL、S3 Total Objects = 0
```

决定性证据是**上传指标一个都没注册**:

```
gw_raw_body_payload_bytes_total{kind="client_request",storage="external"} 37,262,237   ← 有 external 分类
gw_raw_body_upload_queue_depth 0
gw_raw_body_emitter_dropped_total 0
（rawBodyExternal 指标族完全不存在）
```

`finalizeExternalPayload` 的三条分支(`unwired` / 失败原因 / `ok`)任意一条走过,`rawBodyExternal` 就会出现。它一条都没有 ⇒ 该函数**从未被调用**。事件被打上 `PayloadStorage=external` + `PendingPayload`,带着空 `payload_uri` 直接进 Kafka;消费端 `prepareExternal` 见空 URI 走 terminal 丢弃:

```go
// tokenplatform-rawbody-consumer internal/rawbody/ingest/service.go:116
if ev.PayloadURI == "" { s.recordTerminal("missing_payload_uri"); return ResultTerminal, ... }
```

消费端计数印证:海外两个 pod 的 `rawbody_terminal_missing_payload_uri` = 236 / 281 且在增长。

### RC-4 国内没有可用的对象存储,且不是配置能补的

```go
// internal/infra/config.go:436 —— 无 endpoint、无 AK/SK
type RawBodyS3Config struct { Bucket, Region, Prefix, SSEMode, KMSKeyID string }

// internal/observe/raw_body_store_s3.go:90-98 —— 只设 region,无 BaseEndpoint / path-style / 静态凭据
loadOpts = append(loadOpts, awsconfig.WithRegion(cfg.Region))
awsCfg, _ := awsconfig.LoadDefaultConfig(ctx, loadOpts...)
return newS3RawBodyStoreWithClient(s3.NewFromConfig(awsCfg), cfg), nil
```

`go.mod` 锁 `aws-sdk-go-v2/service/s3 v1.27.11`(2022 年模块,早于 `BaseEndpoint` / `AWS_ENDPOINT_URL_S3` 落到 service client),靠环境变量指向 OSS 也不可行。cn 账号下 4 个 OSS 桶(registry / invoice / myfiles / loki)中没有 rawbody 桶。

对照:国内 billing 的发票存储用的是自己实现的原生 provider(`INVOICE_STORAGE_PROVIDER: "aliyun_oss"` + `INVOICE_OSS_ENDPOINT` + AK/SK secret),Go 网关侧没有对应实现。

实测后果(开闸后、抬内联上限前):657 KB 的 `client_request` / `upstream_request` 全部丢弃,只有 605~653 B 的 response 两侧入库。

### RC-5 ACR 免密拉取的 watchNamespace 漏了 monitoring,该 ns 靠手工临时令牌顶着并已过期

`monitoring` 不在 `aliyun-acr-credential-helper` 的 `watchNamespace` 清单内,helper 从不给它下发/刷新凭据。7-31 有人手工 `kubectl apply` 了一份 pull secret 顶着,内含**1 小时有效期**的 STS 临时令牌,过期后无人刷新。

```
helper 覆盖的 6 个 ns:argocd / default / logging / nats / raytone-prod-aliyun-beijing / searxng
  → 令牌过期时刻完全相同(08-08 04:54:21),同一轮统一签发,均有效
monitoring:7-31 02:32 手工 apply,1 小时令牌,早已过期
```

**ACR 令牌是实例级的**,一份有效令牌能拉该实例下任意 namespace 的仓库。所以问题与 `raytone-logging` 仓库的授权、与 worker 节点角色的授权范围**都无关**,唯一变量是"用哪个 k8s namespace 的 secret 去拉"。node-exporter 跑在 `monitoring`,用的就是那份过期令牌。

带着过期令牌去认证返回 401,**比没有 secret 更糟** —— 它盖掉了匿名拉取路径。老节点因镜像已缓存、`imagePullPolicy: IfNotPresent` 从不触发拉取,问题被掩盖了 6 天;今天新增节点立刻暴露成 `ImagePullBackOff`。

排查中的两个弯路,记下来避免重犯:

- **查组件用错了名字**。托管版的 addon 名带 `managed-` 前缀,实际是 `managed-aliyun-acr-credential-helper`;用 `aliyun-acr-credential-helper` 查 API 会得到 `AddonNotFound`,从而误判"组件没装"。托管版跑在托管控制面,集群内查不到 Deployment/Pod、也没有 `acr-configuration` ConfigMap,这些都不是故障信号。正确的查法是 `cs ListClusterAddonInstances`。
- **企业版实例必须在 `AcrInstanceInfo` 里显式声明**。该项为空时,`watchNamespace` / `serviceAccount` 配得再对也不会为 EE registry 签发凭据 —— 这是本次 helper 不工作的直接原因。

顺带验证了一条(在无 secret 状态下测的,独立成立):**ACR 企业版的 VPC endpoint 即使仓库设为 PUBLIC 也仍然要求认证**。把 15 个仓库改成 PUBLIC 后,报错从 `401 Unauthorized` 变为 `insufficient_scope: authorization failed`,匿名依旧被拒 —— 该路径无效,已全部改回 PRIVATE。

**helper 的下发时机(实测)**:它不是事件驱动补偿,而是**配置变更时下发一轮 + 接近过期(`expiringThreshold`)时刷新**。删掉某个 ns 的 secret 后 20 分钟没有自动重建,直到再改一次组件配置才重新下发。运维含义:误删 pull secret 不会自愈,需要触发一次配置变更。

### RC-6 ACK 节点 pod 密度上限没有余量

```
allocatable.pods = 23 / 节点(Terway ENI 限制,ecs.u1-c1m4.xlarge)
4 节点 = 92 槽位;KEDA 顶到 12 副本时占用 91/92
后果:gateway 滚动更新被拒
     FailedScheduling: 0/4 nodes are available: 4 Too many pods.
                       preemption: No preemption victims found
```

CPU / 内存都不是瓶颈(requests 57~76% / 24~42%),纯粹是 pod 数量上限。**监控节点资源时看 CPU 和内存会漏掉这个维度。**

---

## 3. 本次已做的变更

### Git 提交

| 仓库 | commit | 内容 |
|---|---|---|
| aws-eks-workload-apps | `197230e` | 两个 prod 的 consumer `enabled: false → true` |
| aws-eks-raytone-k8s | `d18264c6` | 海外 gateway 开生产端总闸(EVENT + CAPTURE 同时置 true) |
| aws-eks-raytone-k8s | `fd8235c2` | 国内 gateway 开生产端总闸 |
| aws-eks-raytone-k8s | `f811da5b` | 国内 `GATEWAY_RAW_BODY_INLINE_BYTES` 4 KiB → 256 KiB |
| aws-eks-raytone-k8s | `11269a1c` | 国内 `maxReplicas` 12 → 2(pod 槽位耗尽时的临时止血) |
| aws-eks-raytone-k8s | `a8d85bab` | 国内 `maxReplicas` → 24(= topic 分区数,补节点后) |
| aws-eks-raytone-k8s | `3bffa1e9` | 海外 `maxReplicas` 12 → 24 |

### 集群 / 云资源操作(不在 IaC 内,需补齐)

- 新增 ACK 按量付费节点池 `raytone-prod-aliyun-bj-app-postpaid`(`npceef7b85c1d048c49b91dc5260be9840`):`ecs.u1-c1m4.xlarge × 2`、PostPaid、`desired_size=2`、克隆现有池的 vswitch / 安全组 / 密钥对 / 镜像 / 系统盘。pod 槽位 92 → 138。**集群未装 cluster-autoscaler,弹性节点池不会自动加节点,故用固定 size。**
- 重装并修正 `managed-aliyun-acr-credential-helper`(托管版)配置,最终值:
  ```json
  { "AcrInstanceInfo": [{"instanceId": "cri-bcaf32kdltboox4l", "regionId": "cn-beijing"}],
    "watchNamespace": "all", "serviceAccount": "*",
    "expiringThreshold": "20m", "enableRRSA": true }
  ```
  经 `cs ModifyClusterAddon` 提交(task `T-6a749d3c0a39e001eb0000c8`)。生效后有 pull secret 的 namespace 由 6 个增至 12 个。
- `monitoring` ns 的 pull secret 期间曾用手工签发的 1 小时令牌止血两次,**最终已由 helper 于 22:43:30 接管**(令牌到期 08-08 04:54:21,覆盖 VPC + 公网两个 registry)。手工版本备份在 `/tmp/acr-secret-monitoring-backup.yaml`(临时路径,可丢弃)。
- ACR `raytone-logging` 下 15 个仓库曾改为 PUBLIC 用于验证,**已全部改回 PRIVATE**。

### 验证结果

```
海外  consumer 2 副本 / gateway 2 副本,Synced+Healthy,零报错
     开闸后新行:client_request inline 2,513 B / upstream_request inline 2,649 B(12:34:19Z)
     KEDA lag 0,完全追平
国内  consumer 24 副本全 1/1,node-exporter 6/6,全集群无非 Running pod
     抬内联上限后:request 两侧入库,单条最大 231,664 B(226 KB)
     raw_body_events 4,949,760 → 持续增长
     request_events 补数中:最新事件时间 7-30 → 8-05,最新入库时间 = 当前
```

---

## 4. 遗留问题

### P0 — 数据正在丢

| # | 问题 | 现状与证据 | 处置 |
|---|---|---|---|
| L-1 | **外部 payload 上传链路从未生效,大 payload 持续丢弃** | 见 RC-3。海外 391 万条历史 external_ref 的 `payload_uri` 全 NULL、S3 0 对象;`rawBodyExternal` 指标从未注册 ⇒ `finalizeExternalPayload` 未被调用。消费端 `terminal_missing_payload_uri` 持续增长 | 需改业务代码。先补可观测(上传成功/失败计数、失败原因),再定位为何 drain worker 不触发 |
| L-2 | **国内 >256 KiB 的 payload 仍全部丢弃** | 抬内联上限只覆盖 ≤256 KiB;`gw_raw_body_payload_bytes_total{kind="client_request",storage="external"}` 仍在累加 | 需改业务代码:给 `RawBodyS3Config` 加 `endpoint` + AK/SK + path-style(或按 billing 的路子加原生 `aliyun_oss` provider),并评估升级 `aws-sdk-go-v2/service/s3` 对 OSS 的兼容性;IaC 侧建 OSS 桶 + AK/SK secret |

### P1 — 会再次引发误判或故障

| # | 问题 | 现状与证据 | 处置 |
|---|---|---|---|
| L-3 | **KEDA 只监控 3 条流水线中的 1 条** | 见 RC-2。`request_events` 当前积压 **368,066 条**,对 KEDA 完全不可见;三条流水线共用副本数,由 raw_body 的 lag 单独决定 | 纯配置:`scaledobject.yaml` 增加第二个 kafka trigger(`request-event-ingest` / `gateway.request_events`)。KEDA 多 trigger 取副本数最大值,不会互相压制。更彻底的做法是把 `request_events` 拆为独立服务(高吞吐大 payload 与元数据小消息的扩缩需求不同) |
| ~~L-4~~ | ~~ACR 免密拉取仍是手工临时令牌~~ | **已解决(2026-08-06 22:43)**。托管版 helper 装好并补齐 `AcrInstanceInfo` + `watchNamespace: all` + `serviceAccount: *`;`monitoring` 的 secret 已由 helper 接管(令牌到期 08-08 04:54:21);新节点实拉测试 32 秒起 1/1,6/6 全绿 | 遗留一条运维注意:helper 只在配置变更 / 临近过期时下发,误删 pull secret 不会自愈,需触发一次配置变更 |
| L-5 | **节点池不在 IaC 内** | 国内 ACK 节点层无 IaC,本次新增节点池是 CLI 手工创建;两个旧池是 PrePaid、新池 PostPaid | 补进节点层文档 / IaC;并明确 pod 密度(23/节点)作为容量规划的一等指标 |
| L-6 | **无 cluster-autoscaler,新节点池是固定 2 台常开** | `kubectl get deploy -A \| grep autoscaler` 零命中,故 `desired_size=2` 固定 | 要做到闲时缩容省钱,需单独安装 cluster-autoscaler 并将节点池改为弹性(min 0 / max 2) |

### P2 — 需要核实或清理

| # | 问题 | 现状与证据 | 处置 |
|---|---|---|---|
| L-7 | **Kafka 消息保留时长的文档值与实际值不一致** | 设计文档写 7 天(`retention.ms = 604800000`,见架构图与 `2026-05-21-raw-body-capture-design.md`),但实测 `gw.raw_body` 现存 **281,679 条**且绝大多数产生于 7-21 之前(≥16 天),说明实际保留远超 7 天。只读 AK 读不到 `Config` 字段,无法执行 `DescribeConfigs` | 在控制台或用有权限的 AdminClient 核实实例级 / topic 级真值,并与文档对齐 |
| L-8 | **积压的最老部分正贴着 retention 删除线** | `p5` 保留下沿 `Min=232765` vs 消费位点 `236152`(余量 3,387);`p2` `Min=335750` vs `338322`(余量 2,572) | 本次不心疼(这批老消息都是已入库的重复,`ON CONFLICT (event_id) DO NOTHING` 幂等去重),但需知晓:消费追不上时 retention 会直接删数据 |
| L-9 | **`ops_events` 管道从未收到消息** | `ops_events` 表 0 行;`ops-event-ingest` 消费组积压 0 | 确认网关是否本就不发 ops 事件;若不需要则关闭该管道(topic 置空即禁用),减少无用消费组 |
| L-10 | **抓取策略是"全开"默认值,100% 采样** | `RawBodyCapturePolicy.ApplyDefaults()`:4 侧全抓、`sample_rate_permille=1000`、成功+失败都抓、`retention_class=hot_30d`;两个 prod 都未配置 `raw_body_capture_policy` | 评估是否需要收窄(如 `sample_rate_permille: 50` 或 `capture_errors_only: true`),权衡取证价值与 Kafka / PG / S3 成本 |
| L-11 | **`raw_body_events` 表无 `failure_reason` 列** | 两个 prod 的库都只有 `payload_uri`;`failed:*` 的原因写不进库,导致"为什么丢"无法从数据侧回溯 | 加列并回填口径,是排查 L-1 的前置条件 |
| L-12 | **高 pod 密度下 gateway 启动会被 DNS 抖动打死** | 本次观察到一次 exit 1:`redis connect failed: dial tcp: lookup r-2ze28c6ad1a0f834.redis.rds.aliyuncs.com: i/o timeout`,2 秒即 fatal,重启后正常 | 评估启动阶段 Redis 连接加重试 / 退避,避免单次 DNS 超时导致 fatal |
| L-13 | **secret 备份留在临时路径** | `/tmp/acr-secret-monitoring-backup.yaml` | 转存到正式位置或确认可丢弃 |
| L-14 | **SSE frame_ref 放大约 50×,且放大出的数据 95% 不可用** | 海外开闸窗口(4 小时)实测:**218 个请求产生 10,947 条 raw_body 事件**,其中 `external_ref / upstream_response` 占 **10,436 条(95.3%)**。这批 frame_ref 指向的聚合事件无 URI(上传未成功),库中又缺 `aggregate_event_id`,两头都断 ⇒ 少量请求即可产生数百万行不可用数据(现存国内 466 万 / 海外 391 万行即此形态) | 重开 raw-body 前必须处理:对失败流的逐帧展开设上限,或改为紧凑存储(单条聚合 + 偏移数组),而非每帧一行。与 `L-2`/`L-11` 同批评估 |

| L-16 | **批量写入被逐条阻塞抵消,单分区吞吐恒为 1 条/秒** | 三处叠加(代码位置已核对 `origin/prod`):`consumer/source.go:19-33` 的 `Run` 严格串行(`FetchMessage` 单条 → `Handle` → `Ack` 逐条 `CommitMessages`);`store/postgres.go:97-116` 的 `Insert` 阻塞等批次 ack;`store/batch_inserter.go:141-142` 的 `FlushInterval<=0` 默认 1s。⇒ 单分区永远只有 1 条消息在飞,`BatchSize: 1000` 永远凑不满,1s 定时器成为每条消息的固定延迟。实测 p22:`172,741 → 172,802 / 60s = 61 条/分钟`。这也是 8-06 夜间"24 副本顶格仍追不上生产"的根源(理论上限 24 条/秒 = 1,440 条/分钟 vs 生产 1,015 条/分钟,余量仅 1.4 倍)。另注:`SQLStore.Exists`(`postgres.go:89-91`)在 PG 路径是空桩,恒返回 `false`,判重完全依赖 `ON CONFLICT DO NOTHING` | **已缓解**(2026-08-07):两地 `flush_interval` 1s → 100ms(`3d1257d1` 国内 / `24a03b43` 海外),实测 61 → 606 条/分钟(9.9×,与理论 10× 吻合),国内积压消化 8.9h → 55min,海外 45,743 条约 20min 清完。**根治仍需改代码**:消费端改批量拉取 + 批量提交,使 `BatchSize` 生效。改造须处理:批内部分失败时整批 ack 同一 error 且不得提交任何位点、rebalance 时在飞批次归属、每分区顺序保证、批内 terminal 消息走 DLQ 而其余正常入库 |
| L-17 | **`Nack` 是空实现,retryable 消息会被静默跳过且永不重读(P0)** | `source/kafka/source.go:66` `func (m *message) Nack(error) error { return nil }`;`consumer/source.go:29-31` 的 `Run` 仅在 handler 返回 error 时退出。⇒ 出现 `ResultRetryable`(`insert_failed` / `dedupe_failed` / `queue_full` / `store_not_configured`)时:`Handle` 返回 `msg.Nack(err)` = nil → 循环继续 → 该消息位点未提交,但**后续消息的 `CommitMessages` 会把 committed offset 推过它** → 该消息永久丢失,且无日志。与 `postgres.go:93-96` 的注释"on flush failure the caller retries the same offset"**实现与文档矛盾**。生产至今未触发(两地 24 pod 的 `retry` / `insert_failed` / `queue_full` / `dropped` 指标均为空),但 PG 抖动即会静默丢数据 | 需改代码:`Nack` 实现真正的重试或 DLQ 投递;或让 `Run` 在 retryable 时暂停该分区并重试同一位点。修复前建议加告警:任一 retryable 计数 > 0 即告警 |

> ~~L-15~~ 曾提出"海外 `request_events` 自 7-30 起无新数据入库",**经复查不成立,已撤销**:原判断源于用 `occurred_at`(事件发生时间)而非 `ingested_at`(入库时间)过滤的查询口径错误。实测海外 `request_events` 总量由 185,045(2026-08-06 23:19)增至 234,268(08-07 01:45),**新增 49,223 行**,事件时间已追到 `2026-08-04 21:52Z`,待消费约 6,000 条 —— 与国内同样在正常回补。

---

## 5. 复盘要点

1. **"空转"判断必须覆盖服务的全部输入源。** 一个服务消费 N 个 topic 时,单一 trigger 的指标不足以判定它是否在工作。
2. **服务名要反映全部职责。** `tokenplatform-rawbody-consumer` 同时承担 request/ops 事件入库,名字掩盖了两条链路。
3. **配置齐全 ≠ 链路可用。** 海外的桶、IRSA、启动日志全部正常,上传却 49 天 0 成功 —— 只有端到端的成功计数才能证明链路通。
4. **过期的凭据比缺失的凭据更危险。** 空/过期的 imagePullSecret 会盖掉匿名拉取,把可恢复的失败变成硬 401。
5. **镜像缓存会掩盖凭据故障数月。** `IfNotPresent` + 长期不变的 tag,使拉取权限问题只在加节点时暴露。
6. **容量规划要包含 pod 密度。** Terway ENI 的 23 pod/节点 上限先于 CPU / 内存成为瓶颈。
7. **`git log -S` 不能用来追踪配置值的变化。** 需要搜带值的字面量,否则会得出"这个开关从未被改过"的错误结论。
8. **托管版组件在集群内查不到工作负载,不等于没装。** 名字带 `managed-` 前缀,查询要用 `cs ListClusterAddonInstances` 而不是猜名字调 `DescribeClusterAddonInstance`;"集群里没有 Pod / 没有 ConfigMap"对托管版是正常现象。
9. **令牌是实例级的,别按仓库 namespace 去推权限边界。** 一份有效 ACR 令牌覆盖整个实例;拉取失败要先看"用的是哪个 k8s namespace 的 secret、那份令牌是否有效",而不是先去查仓库授权。
10. **凭据同步组件不一定有补偿逻辑。** 本例 helper 只在配置变更 / 临近过期时下发,删掉的 secret 不会自愈。依赖"控制器最终会修好"是不安全的假设。
11. **"有批量写入"不等于"批量生效"。** 本例 `BatchSize: 1000` 从未生效过 —— 上游逐条阻塞等确认,批里永远只有 1 条,批处理的 flush 定时器反而变成每条消息的固定延迟。判断吞吐瓶颈要看**端到端每条消息的实际等待**,而不是配置里的批大小。
12. **`Nack` 之类的"占位实现"是静默数据丢失的高发点。** 返回 `nil` 的空实现会让调用方以为已处理,而位点会被后续消息推过去。这类实现必须与其文档注释一起校验 —— 本例注释写"caller retries the same offset",实现里没有任何 retry。
