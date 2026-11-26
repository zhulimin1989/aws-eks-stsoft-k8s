# 变更方案:暂停 raw-body 生产端 + 让 request_events 参与 KEDA 伸缩

- 提出日期:2026-08-06(v4:2026-08-07,依第三轮评审意见修订)
- 环境:`prod-aws-use1`(海外)、`prod-aliyun-beijing`(国内)
- 变更类型:配置变更(**6 个文件**,不涉及业务代码,不涉及数据库)
- 审核人:待确认
- 关联文档:`docs/2026-08-06-rawbody-restore-rca.md`
- 审批状态:**已批准(2026-08-07,亚明总)**。§8.1、§8.5、§8.7 三项均已明确确认;第三轮评审结论为「有条件批准,无技术阻断项」。按 §6 的 4 个节点分阶段执行。
- 修订说明:v2 修正 v1 三处推断写成事实的问题并补上漏掉的 P0(§2.2b);v3 修正「聚合事件 0 行」「全部死数据」「几十条」「满量入库」等口径;v4 修正「零报错」「inline 行数≠聚合事件数」「SSE 必然中断」三处表述,并把 KEDA 阶段也拆成分环境推进。修订对照见 §9。

---

## 1. 一句话说明

今天恢复了 rawbody 全链路,但实测发现**没有观察到任何大 payload 成功进入对象存储**(`payload_storage='external'` 的聚合事件 0 行入库、两个上传指标族均缺失、S3 对象数 0)、**已存的 857 万行 `external_ref` 记录在当前 PostgreSQL 结构下无法按设计关联与切片还原**,且**消费端已顶格仍追不上生产**;建议先暂停 raw-body 生产端(保留消费端),同时让 `request_events` 的积压参与 KEDA 伸缩,把算力让给真正承担审计对账的那条链路。等上传链路与 PostgreSQL 契约都修好后再重开。

**历史 `external_ref` 数据在完成 Kafka 可恢复性评估前一律不得清理**(见 §2.2b、§8.5)。

---

## 2. 现状(实测,时间戳标注在各条)

### 2.1 今天已完成的恢复

| 项 | 状态 |
|---|---|
| consumer(两个 prod) | `enabled: true`,`Synced/Healthy`,Pod 无 CrashLoop;**但存在 terminal discard 计数**(`rawbody_terminal_missing_payload_uri` 持续增长,见 §2.2a④) |
| 海外生产端总闸 | 已开(`d18264c6`),有新数据入库 |
| 国内生产端总闸 | 已开(`fd8235c2`) |
| 国内内联上限 | 4 KiB → 256 KiB(`f811da5b`) |
| KEDA 上限 | 两个 prod 均 `minReplicas: 2 / maxReplicas: 24`(= 分区数) |
| 节点容量 | 国内新增按量付费节点池 ×2,pod 槽位 92 → 138 |
| ACR 免密拉取 | 托管版 helper 已修复并接管凭据下发 |

### 2.2 促使暂停的四个实测事实

#### (a) 没有任何大 payload 成功进入对象存储

**这里先纠正一个概念**(v1 用错了证据):`external_ref` **不是**"大 payload 走了外部存储"的形态。按 `tokenplatform-gateway/internal/model/raw_body_event.go:27-34`,它是 PR-2 SSE Hybrid 的 **frame_ref** 形态 —— 纯元数据、自身不带 payload,通过 `AggregateEventID` 指向聚合事件,再用 `(PayloadURI, PayloadByteOffset, PayloadByteLength)` 切片还原。消费端对它**不校验 URI、不取对象、不校验 checksum**(`tokenplatform-rawbody-consumer/internal/rawbody/ingest/service.go` 的 `case model.StorageExternalRef` 是空 case)。所以"`external_ref` 的 `payload_uri` 为 NULL"**不能**用来证明上传失败。

真正的证据是这四条:

```
① 库里 payload_storage='external' 的聚合事件 = 0 行
   国内:external_ref 4,661,259  /  inline 303,917  /  external 0
   海外:external_ref 3,912,660  /  inline 114,416  /  external 0
   ⇒ 应当携带对象存储 URI 的那类聚合事件,一条都没有入库
   注:这不等于"所有聚合事件都没有"。inline 行里也包含 SSE 聚合事件
      —— 未超过内联阈值的聚合正文以 inline 形态入库,正文在库内可用。
      本条只针对"超过阈值、应走外部存储"的那部分。
② 海外 S3 桶 raytone-gateway-rawbody-prod 对象数 = 0
   (桶 2026-05-26 创建、IRSA policy 含 PutObject、启动日志 raw body external store: s3 正常)
③ gateway /metrics 中两个上传指标族均完全缺失:
     gw_raw_body_external_upload_total{backend,status}   (internal/observe/raw_body_metrics.go:44-45)
     gw_raw_body_s3_upload_total{reason}                 (internal/observe/raw_body_upload_metric.go:29-30)
   recordRawBodyExternalUpload() 会同时递增这两个(raw_body_metrics.go:84-88),
   而它在 finalizeExternalPayload 的三条分支(unwired / failed:<reason> / ok)上都有调用
   ⇒ 两个都为空,是"该函数未产生任何打点"的强信号
④ 消费端 rawbody_terminal_missing_payload_uri 持续增长(海外两 pod 236 / 281)
   对应 service.go:116 的 payload_uri=="" → ResultTerminal(丢弃,不写行)
```

①④ 互相印证:聚合事件带着空 URI 发出 → 消费端判 terminal 丢弃 → 库里 `external` 为 0。②③ 说明上传侧确实没有成功执行过。

**结论按评审意见收敛为**:当前**没有观察到任何成功落入对象存储的大 payload**,上传链路完整性未通过验证。是否为"从未被调用"仍需在补齐上传指标后确认(见 §7.1)。

#### (b) 已存的 857 万行 frame_ref 在当前 PostgreSQL 结构下不可直接使用 —— v1 漏掉的 P0

`raw_body_events` 表**缺少 frame_ref 赖以还原的全部字段**。实测查询 `information_schema.columns`,下列列**全部不存在**:

```
aggregate_event_id      ← frame_ref 的 join key
payload_byte_offset     ← 切片起点
payload_byte_length     ← 切片长度
frame_count
failure_reason          ← 失败原因(row.FailureReason 在代码里赋值了,但库里无处可落)
```

而 PG writer 的列清单(`internal/rawbody/store/postgres.go:143-153`)也确实没有这些列。代码注释写着 `Validate() already required AggregateEventID non-empty so the join key is guaranteed` —— **join key 在事件里保证非空,却根本没写进库**。

后果:国内 466 万 + 海外 391 万行 frame_ref,**仅靠当前 PostgreSQL 行无法按设计关联和切片还原** —— 它们指向哪个聚合事件、切哪一段字节,库里都没有记录。

**但不能定性为"永久死数据"**,仍存在部分恢复可能,必须先评估再决定处置:

1. **部分聚合正文仍在库内**:国内共有 303,917 行、海外共有 114,416 行 `inline` 数据,**其中一部分**为 SSE 聚合正文(未超内联阈值,正文可用)。这不是"聚合事件数量" —— 需按事件特征(`capture_kind` / `is_final` / `frame_seq` / `stream_end_reason`)进一步识别可恢复集合。
2. **Kafka 原始消息若未过期可重放补齐**:`external_ref` 消息体本身携带 `AggregateEventID` / `PayloadByteOffset` / `PayloadByteLength`(`internal/model/raw_body_event.go`),补列后重放即可回填。
3. **可用 `request_id` + `capture_kind` + `attempt_index` 做辅助关联**,但**不保证无歧义**,只能作为兜底。

**重放有一个必须一并解决的约束**:现有写入是 `ON CONFLICT (event_id) DO NOTHING`(`internal/rawbody/store/store.go:41`)。即使补列后直接重放,相同 `event_id` **不会更新旧行**。因此恢复方案必须包含二者之一:

- 重放到**临时 staging 表**,再定向回填主表;或
- 改为**仅针对缺失字段的 `ON CONFLICT ... DO UPDATE`** 修复模式(须限定只更新缺失列,避免覆盖已有正确数据)。

**在完成 Kafka 可恢复性评估之前,禁止删除任何历史 `external_ref` 数据。**

这也改变了重开的前置条件:**只修对象存储不够,必须同时补齐 PostgreSQL 契约**(见 §7.3)。

#### (c) 消费端已顶格,仍追不上生产

```
21:28  topic gw.raw_body 281,679 条   未消费 228,459
23:19  topic gw.raw_body 352,739 条   未消费 232,787
→ 生产 ≈ 1,015 条/分钟,消费 ≈ 976 条/分钟,净落后 ≈ 39 条/分钟
```

副本已 24 = 分区数,**无法再扩**(超过分区数的副本拿不到分区)。

#### (d) 它在和 request_events 抢同一批 pod

一个服务三条流水线共用 24 个副本的 CPU;KEDA 只按 `gw.raw_body` 的 lag 伸缩,`request_events` 的积压对伸缩决策完全不可见。

```
gw.raw_body              未消费 232,787   (审计原文,非核心链路)
gateway.request_events   未消费 159,813   (结构化审计与对账;23:19 时为 245,464,在降)
gateway.ops_events       未消费 0         (从未收到消息,空管道)
```

### 2.3 关于 7 月数据的定性

**(i) raw_body 在 7-21 → 8-06 期间没有产生过任何数据**,不是"Kafka 过期补不回"。生产端 7-21 关闸(`675b192c` / `ab2818fc`),消费端到 7-30 才停,期间 9 天消费者在跑但无消息可吃。**即使 Kafka 保留 90 天,这段原文也不存在。** 断点实测 `max(captured_at) = 2026-07-21 16:58:49`,与关闸 commit 日期一致;此前流传的"7-23"不准确。

**(ii) `request_events` 已恢复消费,最新事件时间已追到当前,但完整性尚未确认。**(v1 写"已完整回补"是错的,已更正)`max(occurred_at)` 只能证明**至少一个分区**追到了最新,不能证明全部分区追平。实测按分区:

```
consumer group request-event-ingest / topic gateway.request_events(24 分区)
  已追平(lag ≤ 0)的分区:4 个
  仍有积压的分区:      20 个        总未消费 159,813
  最大积压:p8 9,391  p13 9,322  p12 9,269  p9 9,125  p23 8,921
```

验收"全量恢复"的条件(采纳评审给出的口径):

1. `request-event-ingest` **每个分区** lag 为 0 或稳定在实时波动范围;
2. 每个分区的 committed offset 接近 log-end offset;
3. 7-30 → 8-06 按小时/分区的数量与 Gateway 侧或其他事实源核对。

**(iii) Kafka 保留时长:观察表明可能存在较老消息,但无法据此确定 retention,以 `DescribeConfigs` 与 Kafka record timestamp 为准。**(v1 直接写">16 天"证据不足;v2 引用的"今天重开后只发了几十条"与 §2.2c 实测的 ≈1,015 条/分钟自相矛盾,该论据已删除)现有观察仅为:开闸前(生产端关闭状态下)消费端确实在消费 `gw.raw_body` 消息,且未产生新行。这不足以证明 Kafka record 保留了 16 天 —— record timestamp 可能与业务 `captured_at` 不一致,也不能排除期间发生过重放或重新生产。需补齐的证据:

- topic 与实例级 `retention.ms` / `retention.bytes` 的 `DescribeConfigs` 实际值;
- 最老 Kafka record 的 timestamp;
- topic 使用 `CreateTime` 还是 `LogAppendTime`;
- 是否发生过重放/重新生产。

**定性结论**:本次是**审计原文缺失**(7-21 起未捕获),不是生产业务中断,不影响 API 调用成败,不影响 `billing_events` 已产生的计费与扣费。`request_events` 承担的结构化审计正在恢复,完整性待按 (ii) 的三条验收。

---

## 3. 变更内容(6 个文件)

### 3.1 关闭两个 prod 的 raw-body 生产端总闸(4 个文件)

`prod-aws-use1/gateway/templates/configmap.yaml`、`prod-aliyun-beijing/gateway/templates/configmap.yaml`:

```diff
- GATEWAY_RAW_BODY_CAPTURE_ENABLED: "true"
- GATEWAY_RAW_BODY_EVENT_ENABLED: "true"
+ GATEWAY_RAW_BODY_CAPTURE_ENABLED: "false"
+ GATEWAY_RAW_BODY_EVENT_ENABLED: "false"
```

两个 `configmap-yaml.yaml` 的 `raw_body_event_enabled` / `raw_body_capture_enabled` 同步改回 `false`(env 优先,两处保持一致避免歧义)。

**保留** 国内 `GATEWAY_RAW_BODY_INLINE_BYTES: "262144"` —— 不生产时无副作用,重开才有意义。

### 3.2 给 ScaledObject 增加第二个 trigger(2 个文件)

两个环境的 `tokenplatform-rawbody-consumer/templates/scaledobject.yaml`:

```diff
   triggers:
     - type: kafka
+      name: raw-body-lag
       metadata:
         bootstrapServers: {{ .Values.keda.bootstrapServers | quote }}
         consumerGroup: rawbody-ingest
         topic: gw.raw_body
         lagThreshold: {{ .Values.keda.lagThreshold | quote }}
         offsetResetPolicy: latest
       authenticationRef:
         name: tokenplatform-rawbody-consumer-kafka
+    - type: kafka
+      name: request-event-lag
+      metadata:
+        bootstrapServers: {{ .Values.keda.bootstrapServers | quote }}
+        consumerGroup: request-event-ingest
+        topic: gateway.request_events
+        lagThreshold: {{ .Values.keda.lagThreshold | quote }}
+        offsetResetPolicy: latest
+      authenticationRef:
+        name: tokenplatform-rawbody-consumer-kafka
```

要点:

- `bootstrapServers` **必须在每个 trigger 内重复**(KEDA trigger 的 metadata 不共享),取同一个 `.Values.keda.bootstrapServers`,两个 topic 在同一 Kafka 实例。
- 采纳评审建议,给两个 trigger 加 `name`(`raw-body-lag` / `request-event-lag`),HPA 的 external metric 名会带上它,便于识别与排障。
- `TriggerAuthentication` 复用同一个 `tokenplatform-rawbody-consumer-kafka`(同实例同凭据),KEDA 允许多个 trigger 引用同一个 authenticationRef。
- 副本数:KEDA 为每个 trigger 各算一次期望副本,HPA 取**最大值**。故 trigger A lag=0、trigger B lag≈16 万时,期望副本由 B 决定(≈160 → 被 `maxReplicas: 24` 截断为 24),A 不会把它压回 2。
- `minReplicas: 2 / maxReplicas: 24` 不变。

**关于 `offsetResetPolicy`(保持 `latest`,不改为 `earliest`)**:该字段是 **KEDA scaler 侧**参数,只决定"当消费组某分区没有已提交位点时,scaler 如何计算该分区的 lag",**不影响消费者应用自身的 `auto.offset.reset`**。保持现状的理由是:**本次两个消费组都已有有效位点**,该字段当前不生效;在一次止血变更里顺带改变"无位点时的扩缩语义"没有必要,且会引入本次无法验证的行为差异。

(v2 曾写"改成 earliest 会让副本长期不降",该表述不准确 —— 随着 committed offset 前进,KEDA 计算出的 lag 同样会下降。已更正为上述理由。)

评审背后的真问题 —— **消费组位点丢失时消费者是否会跳过历史积压** —— 取决于消费者应用自身的 `auto.offset.reset`,列为 §7.5 独立核查项,并需确认与 scaler 侧语义一致。

### 3.3 不做的事(明确边界)

- 不动 consumer 的 `enabled`,保持运行继续消化积压。
- 不动业务代码,不发版。
- 不动数据库,不删任何历史数据。
- 不动 `gateway.usage_events` / billing 链路任何配置。
- 不动 `ops_events` 空管道(单独议)。

---

## 4. 为什么安全

### 4.1 代码层:raw-body 开关与 request/usage 事件完全独立

`RawBodyCaptureEnabled` / `EffectiveRawBodyCaptureEnabled()` 的全部使用点(非 test)只落在 raw-body 捕获路径:

```
internal/ingress/server.go:482            决定 rc.RawBodyCaptureDecision
                                          关闭时 → observe.DisabledRawBodyCapturePolicy{}(正常分支,非错误路径)
internal/upstream/transport.go:1681,1739  upstream_request / upstream_response 的 raw body 发射
internal/upstream/sse_transport.go:多处   SSE 帧的 raw body 聚合
```

request / usage 事件走独立 emitter 方法与独立 writer,函数体内**无任何 raw-body 条件判断**:

```go
func (e *KafkaEmitter) EmitRequest(event *model.RequestEvent)  // → requestWriter → gateway.request_events
func (e *KafkaEmitter) EmitUsage(event *model.UsageEvent)      // → usageWriter   → gateway.usage_events
```

**代码引用的分支校验**:业务代码生产部署的是 **`prod` 分支**(不是 `main`/`test`/`uat`)。本文所有代码引用已逐一核对到 `origin/prod`:

```
tokenplatform-gateway            origin/prod HEAD = 5f9ee8b  = 海外生产镜像 prod-5f9ee8b-20260715-1307
                                 国内生产镜像 7cb2ea0 亦为 origin/prod 的祖先
tokenplatform-rawbody-consumer   origin/prod HEAD = cda16ff  = 两地生产镜像 prod-cda16ff-*

逐文件比对(本地 uat vs origin/prod):
  raw_body_metrics.go / raw_body_upload_metric.go / raw_body_emitter.go
  raw_body_event.go / raw_body_store_s3.go                      → 无差异
  ingest/service.go / store/postgres.go / store/store.go        → 无差异
  infra/config.go                → 有差异,但仅涉及 ErrorBodyLogCapBytes 注释;
                                   AND 门 config.go:318-320 在 prod 上一字不差
  ingress/server.go              → 有差异(23 行删除),不含任何 raw body 相关行;
                                   482-486 的 RawBodyCaptureDecision 分支在 prod 上完全一致
```

### 4.2 生产实证:该配置组合已连续运行 16 天

2026-07-21 → 2026-08-06,两个 prod 正是"raw_body 关、request_events 开"的状态:

```
request_events 在 RawBody 关闭期间持续正常生产和入库:
                        7-27 33,748  7-28 29,774  7-29 27,448  7-30 22,962(均在 7-21 关闸之后)
billing usage_events:   消费组 billing-ledger-v1 积压个位数,持续健康
业务:                   正常,无相关故障
```

(不使用"满量"/"完整"表述 —— 在 §2.3(ii) 三项完整性验收通过前,不对完整性下结论。)

本次是**回到一个已验证过的状态**,不是进入未知配置。

---

## 5. 影响面与风险

| 项 | 影响 | 处置 |
|---|---|---|
| gateway 滚动重启 | configmap 变更触发 pod 重建(checksum 注解)。2 副本、maxSurge 先起新后删旧,预期不断服。**主要预期用户影响:可能中断部分在途 SSE 流** —— 是否中断取决于 graceful shutdown、`terminationGracePeriodSeconds` 与连接持续时长,不是必然结果。同时需关注**短时 5xx、连接重置、readiness 波动** | 低峰执行、分区域分批;观察期内盯 5xx 率与 readiness。今天已因开闸滚过两次,均正常 |
| **审计原文缺口不可恢复** | **配置本身可回滚,但暂停期间未捕获的 RawBody 永久无法补回**,属于经审批接受的**持续性数据损失**,不是普通的可逆配置变更 | **需审批人明确接受**(§8.1) |
| KEDA 副本数 | raw_body 追平后其 lag 归零;若不加第二个 trigger,副本缩回 2,`request_events` 积压反而更慢 | 即 §3.2,且执行顺序上**先做 KEDA** |
| 已有积压的处置 | raw_body 现存未消费 232,787。**其中重复率未测** —— 今天有一段观察(表行数在 external_ref 计数增长期间保持 4,949,760 不变)提示当时消费的那批是幂等重放,但**不能据此断定剩余积压全是重复** | 保持 consumer 运行、**优先排空积压**;在抽样比对 Kafka `event_id` 与库主键、给出重复率之前,**不接受依赖 retention 清理积压** |
| ArgoCD 自愈 | 父 app-of-apps 与子 Application 均 `automated{prune:true,selfHeal:true}`;子 App 默认 `ignoreDifferences` 只忽略 Deployment/StatefulSet 的 `/spec/replicas`,**不忽略 ScaledObject** | 变更经 git 生效即为期望态,selfHeal 不会回滚;但也意味着**push 即生效**,需按 §6 分批推进 |
| 消费组位点 | 本变更不改消费组、不重置位点、不改 group_id | 无位点风险;`offsetResetPolicy` 仅作用于 scaler(§3.2) |

---

## 6. 执行顺序(采纳评审建议,分阶段)

采纳评审的保守化建议:**KEDA 阶段也分环境**,不两地同时。

1. **先推国内的 KEDA 双 trigger**(1 个文件)。
2. 验证:HPA 出现**两条** external metric 且均 `ValidMetricFound`;`ScalingActive=True`;确认 `request-event-lag` 能独立把副本撑到 24。
3. **再推海外的 KEDA 双 trigger**(1 个文件),同样验证。
4. **只关国内**的 gateway raw-body 开关(2 个文件)。
5. 观察 15–30 分钟:见 §6.1 验证清单。
6. 再关海外(2 个文件),同样观察。
7. 全程 pod 槽位不超上限(当前国内 138)、无 `FailedScheduling`。

共 4 个推进节点,每个节点验证通过后再进行下一个;任一节点异常即在该节点回滚,不继续推进。

### 6.1 验证清单(每一步都要能真正检出失败)

```
生产端已关:
  cm gateway-config 两个 env 均为 "false"
  gateway pod 全 1/1,无 CrashLoop
  gw_kafka_send_total{topic="gw.raw_body"} 停止增长        ← 关键,只看 cm 值不够
request/usage 未受影响:
  request_events 每分区 lag 持续下降(不能只看 max(ingested_at))
  billing-ledger-v1 消费组积压保持个位数
  gw_kafka_send_total{topic="gateway.request_events"} 持续增长
KEDA:
  HPA 两条 external metric 均有效
  raw_body lag 归零后副本数不缩回 2,而由 request-event-lag 维持
积压:
  request-event-ingest 已追平分区数单调上升(当前 4/24)
```

**回滚**:两项均为纯配置,`git revert` 后 ArgoCD 自动同步;gateway 再滚一次。**但审计原文缺口不随回滚恢复**(§5)。

---

## 7. 重开 raw-body 的前置条件

1. **上传链路修复并可观测**:先补 `gw_raw_body_s3_upload_total{reason=...}` 一类的成功/失败计数,定位 `finalizeExternalPayload` 为何未产生任何打点;修复后海外 S3 能看到对象、库里出现 `payload_storage='external'` 的聚合事件行。
2. **国内对象存储就绪**:给 gateway 增加 `endpoint` + AK/SK(或原生 `aliyun_oss` provider)支持并发版;建好 OSS 桶与凭据。
3. **PostgreSQL 契约补齐(新增,P0)**:
   - migration 增加 `aggregate_event_id`、`payload_byte_offset`、`payload_byte_length`、`frame_count`、`failure_reason`;
   - consumer 的 PG writer 写入这些字段(`rawBodyColumns` 同步);
   - 增加 Kafka → PostgreSQL 契约测试,防止事件字段与表结构再次脱节;
   - 验证 `external_ref → aggregate` 可关联、可按 (offset, length) 还原;
   - 对失败流的逐帧展开设上限或改为紧凑存储,避免少量请求再生成数百万行(现状:466 万行 frame_ref / 30 万行 inline)。
4. **抓取策略显式配置**:当前走 `ApplyDefaults()` 全开默认值(4 侧全抓、`sample_rate_permille=1000` 即 100%、成功+失败都抓、`hot_30d`)。重开前显式设置 `raw_body_capture_policy`,按取证需求收窄,并评估 Kafka / PG / 对象存储容量成本。
5. **消费者位点语义核查**:确认消费者应用在消费组位点缺失时的 `auto.offset.reset` 行为,明确"位点丢失是否会跳过历史积压",必要时调整并写入运行手册。
6. **容量复核**:重开后生产 ≈1,015 条/分钟且消费端已顶格,评估是否需要增加 `gw.raw_body` 分区数(当前 24)以突破副本上限。

---

## 8. 待审核确认的点

1. ~~**【需明确接受】**~~ **已确认(2026-08-07,亚明总)**:接受暂停期间没有新的请求/响应原文用于事后取证,该缺口**永久不可恢复**。暂停时长预计到 §7 的 1–3 项完成。
2. 是否同意"审计原文缺失、非业务中断、不影响计费扣费"的定性,以及 7-21 起缺口**不可恢复**(原因是当时未捕获,而非保留期)的结论。
3. 是否同意 `L-3`(第二个 trigger)随本次一起变更。
4. 执行时间窗:是否需避开业务高峰。主要预期用户影响是**滚动重启可能中断部分在途 SSE 流**;同时需在观察期关注短时 5xx、连接重置与 readiness 波动。
5. ~~**【需明确批准:暂不清理】**~~ **已确认(2026-08-07,亚明总):暂不删除。** 已存 466 万 + 391 万行 `external_ref` 的处置。**现阶段一律不删除**,先完成 Kafka 可恢复性评估(消息是否仍在保留期内、能否重放补齐)与恢复方案设计(staging 表回填 或 定向 `DO UPDATE`),再决定保留/清理。
6. 是否同时处理 `ops_events` 空管道(表 0 行、消费组积压 0)。
7. ~~**【需明确批准:流程例外】**~~ **已确认(2026-08-07,亚明总):IaC 仓直接提交主分支,该仓由 ArgoCD 管理,无需任务分支/PR。**

   分支情况需区分三个仓,此前讨论中造成过混淆,在此固化:

   | 仓 | 生产分支 | 说明 |
   |---|---|---|
   | `tokenplatform-gateway`(业务) | **`prod`** | 另有 `main` / `test` / `uat` 等共 100 个分支;生产镜像出自 `prod` |
   | `tokenplatform-rawbody-consumer`(业务) | **`prod`** | 同上 |
   | `aws-eks-raytone-k8s`(本仓,IaC) | **`main`** | **无 `test` 分支**;所有 ArgoCD Application 的 `targetRevision` 均为 `main` |

   本次变更**只落在 IaC 仓**,按批准走直推 `main`。仍需注意:该仓配合 `automated{prune,selfHeal}`,**push main 等同于直接操作生产**,因此按 §6 的 4 个节点分阶段推进,每节点验证后再进行下一个。

---

## 9. v1 → v2 修订对照(评审意见处置)

| 评审意见 | 处置 | 说明 |
|---|---|---|
| `request_events` "已全量恢复"与自身 lag 数据矛盾 | **采纳** | §2.3(ii) 改为"已恢复消费、完整性未确认",补每分区实测(4/24 追平,总 159,813),并写入三条验收口径 |
| `external_ref.payload_uri=NULL` 不能证明上传失败 | **采纳** | §2.2(a) 换掉该证据,改用聚合事件 0 行 / S3 0 对象 / 上传指标缺失 / terminal 计数四条;结论收敛为"未观察到成功落库的大 payload,完整性未通过验证" |
| 回滚不是"无数据不可逆" | **采纳** | §5 单列一行"审计原文缺口不可恢复",标注需审批人明确接受;§6 回滚段同步 |
| 重开条件遗漏 PostgreSQL 契约缺陷 | **采纳并加重** | 实测五个字段(含 `failure_reason`)在库中**全部不存在**。升级为 §2.2(b) 独立事实 + §7.3 P0 前置条件 + §8.5 待决策。**注:v2 曾将这批数据定性为"死数据",v3 已修正为"当前 PostgreSQL 结构下不可直接使用,恢复可能性待评估"** —— 以 v3 正文 §2.2(b) 为准 |
| "积压过期也不丢数据"缺重复率证据 | **采纳** | §5 改为"重复率未测,不接受依赖 retention 清理积压",并说明现有观察的适用边界 |
| Kafka 保留时长结论不充分 | **采纳** | §2.3(iii) 改为"观察表明可能 >16 天,配置待确认",列出需补的四类证据 |
| 分阶段执行:先 KEDA → 验证 → 单区域 → 观察 → 另一区域 | **采纳** | 见 §6 |
| 两个 trigger 加唯一 `name` | **采纳** | 见 §3.2(`raw-body-lag` / `request-event-lag`) |
| 验证不能只看 `max(ingested_at)`,要看每分区 lag | **采纳** | 见 §6.1 |
| 文件数应为 6 个不是 4 个 | **采纳** | 标题与 §3 已更正 |
| `request_events` 的 `offsetResetPolicy` 改为 `earliest` | **不采纳(理由见 v3 更正)** | 该字段是 KEDA **scaler 侧**参数,只影响"位点缺失时 scaler 如何算 lag",不影响消费者应用的 `auto.offset.reset`。其背后的真问题(位点丢失是否跳过历史)列为 §7.5 独立核查项 |
| "直接推 main 不符合工作流,应从 `origin/test` 建分支" | **部分采纳(v3 升级为采纳)** | 该仓**不存在 `test` 分支**(`git ls-remote --heads origin` 只有 `main`、`feat/nprod-aws-hk`、`fix/gateway-log-hardening`、`fix/gateway-log-hardening-iac`),无法从 `origin/test` 出分支;治理要求已在 v3 落为 §8.7 |

### v2 → v3(第二轮评审)

| 评审意见 | 处置 | 说明 |
|---|---|---|
| "聚合事件 0 行"表述过宽 | **采纳** | §1 与 §2.2(a) 均限定为 `payload_storage='external'` 的聚合事件;补注 inline 行中也包含 SSE 聚合事件、正文在库内可用,避免误判历史恢复可能性 |
| 不能把 857 万 `external_ref` 定性为永久死数据 | **采纳** | §2.2(b) 标题与结论改为"当前 PostgreSQL 结构下不可直接使用";补三条恢复可能(inline 聚合仍在库 / Kafka 未过期可重放 / `request_id`+`capture_kind`+`attempt_index` 兜底但不保证无歧义);补 `ON CONFLICT DO NOTHING` 约束 ⇒ 恢复须走 staging 表或定向 `DO UPDATE`;明确**评估前禁止删除** |
| 上传指标名应统一为实际暴露名 | **采纳(并加强)** | 核代码确认 `recordRawBodyExternalUpload()` 同时递增**两个**指标:`gw_raw_body_external_upload_total{backend,status}`(`raw_body_metrics.go:44-45`)与 `gw_raw_body_s3_upload_total{reason}`(`raw_body_upload_metric.go:29-30`)。§2.2(a) 改用暴露名并指出**两个都缺失**,证据强于原表述 |
| "今天重开后只发了几十条"与 1,015 条/分钟矛盾 | **采纳** | §2.3(iii) 删除该论据,结论改为"观察表明可能存在较老消息,但无法据此确定 retention,以 `DescribeConfigs` 与 record timestamp 为准" |
| §4.2 "满量入库"与完整性未确认冲突 | **采纳** | 改为"在 RawBody 关闭期间持续正常生产和入库",并注明三项验收通过前不使用"满量/完整" |
| `offsetResetPolicy` 的不采纳理由不准确 | **采纳更正** | v2 称改 `earliest` 会"长期不降"有误 —— committed offset 前进后 lag 同样下降。理由改为:两个消费组已有有效位点、该字段当前不生效,止血变更中不顺带改变无位点语义 |
| 直推 main 需显式流程例外 | **采纳** | 新增 §8.7:推荐"从 `origin/main` 建任务分支 + PR 审核",直推则登记为流程例外;明确"此前也直推"不作为安全依据 |

### v3 → v4(第三轮评审)

| 评审意见 | 处置 | 说明 |
|---|---|---|
| §2.1 "零报错"与 terminal discard 计数矛盾 | **采纳** | 改为"`Synced/Healthy`、Pod 无 CrashLoop;但存在 terminal discard 计数",并指向 §2.2(a)④ |
| inline 行数不等于聚合事件数量 | **采纳** | §2.2(b) 改为"共有 N 行 inline,**其中一部分**为 SSE 聚合正文",并要求按 `capture_kind`/`is_final`/`frame_seq`/`stream_end_reason` 识别可恢复集合 |
| "在途 SSE 会断"写成必然结果与唯一影响 | **采纳** | §5 与 §8.4 改为风险表述:"**可能**中断部分在途 SSE,是主要预期用户影响";是否中断取决于 graceful shutdown、`terminationGracePeriodSeconds` 与连接时长;并补充观察项 **短时 5xx / 连接重置 / readiness 波动** |
| §9 v1→v2 对照仍残留"死数据"旧结论 | **采纳** | 该行补注"v2 曾定性为死数据;v3 已修正为『当前 PostgreSQL 下不可直接使用,恢复可能性待评估』,以 v3 正文 §2.2(b) 为准" |
| (优化建议)KEDA 阶段也先国内再海外 | **采纳** | §6 由 3 个推进节点扩为 **4 个**:国内 KEDA → 海外 KEDA → 国内关闸 → 海外关闸,每节点验证后再进行下一个 |
| 评审提到"核对了 origin/test 代码" | **补充澄清** | 两边都成立,是两个仓:**业务仓 `tokenplatform-gateway` 确有 `origin/test`**(共 100 个分支);**IaC 仓 `aws-eks-raytone-k8s` 没有**。前一轮"不存在 test 分支"仅指 IaC 仓。已写入 §8.7 避免再次混淆 |

---

## 10. 执行记录(2026-08-07 01:11 ~ 01:47)

按 §6 的 4 个节点分阶段执行,每节点验证通过后进行下一个。全程无回滚。

| 节点 | 内容 | commit | 结果 |
|---|---|---|---|
| — | 方案 v4 定稿 + 批准记录 | `4fcc6ecf` | 文档 |
| 1 | 国内 ScaledObject 加 `request-event-lag` trigger | `133eea76` | ✅ 01:11 生效 |
| 2 | 海外 ScaledObject 加同一 trigger | `e64b5bff` | ✅ 01:14 生效 |
| 3 | 国内 gateway 关 raw-body 生产端 | `0520bb75` | ✅ 01:17 关闸,15 分钟观察通过 |
| 4 | 海外 gateway 关 raw-body 生产端 | `49d3cf1c` | ✅ 01:35 关闸,5 个采样点通过 |

### 10.1 节点 1/2 验证

```
两地 ScaledObject:Ready=True  Active=True  Fallback=False  Paused=False
triggers:raw-body-lag + request-event-lag
HPA 出现两条 external metric,均 ValidMetricFound:
  s0-kafka-gw-raw_body
  s1-kafka-gateway-request_events
minReplicas 2 / maxReplicas 24 未变;两地 consumer 均稳定 24 副本
```

### 10.2 节点 3(国内)观察记录

关闸 01:17,5 个采样点(01:23~01:32):

```
[1] 01:23:40 gw=1/1 1/1 restarts=0 | request_events 39 usage_events 39 | req_lag=99,059 追平4/24 | billing_lag=0
[2] 01:25:52 gw=1/1 1/1 restarts=0 | request_events 43 usage_events 43 | req_lag=96,589 追平6/24 | billing_lag=1
[3] 01:28:04 gw=1/1 1/1 restarts=0 | request_events 50 usage_events 50 | req_lag=94,226 追平6/24 | billing_lag=0
[4] 01:30:21 gw=1/1 1/1 restarts=0 | request_events 57 usage_events 57 | req_lag=91,772 追平6/24 | billing_lag=0
[5] 01:32:36 gw=1/1 1/1 restarts=0 | request_events 66 usage_events 66 | req_lag=89,346 追平6/24 | billing_lag=0
consumer 全程 24/24
```

关键判据:

- `gw_kafka_send_total{topic="gw.raw_body"}` 的指标行**在新 pod 上始终不出现**(Prometheus counter 首次使用才注册)⇒ 关闸生效,一条未发。关闸前累计 10,874 条。
- `gateway.request_events` 与 `gateway.usage_events` 同步等量增长 ⇒ 请求处理与计费链路未受影响。
- 库侧:`raw_body_events` 的 `max(captured_at)` 停在 **01:17:20**(关闸时刻);`request_events` 的 `max(ingested_at)` 持续为当前时刻。
- consumer 未因 raw_body 生产停止而缩回 2 副本 ⇒ 节点 1 的第二个 trigger 起到了预期作用。

### 10.3 节点 4(海外)观察记录

关闸 01:35,5 个采样点(01:36~01:47):`gw=1/1 1/1 restarts=0`,两条 HPA metric 持续上报,consumer 24/24,全集群无非 Running pod。关闸前累计 45,743 条 raw_body。

海外该时段**无 LLM 流量**(`gw_requests_total` 仅 `health` 与 `other`,无 `chat_completions`/`messages`),故 `gw_kafka_send_total` 整族不出现属正常现象,不能作为"事件发射被破坏"的证据。该维度的正面验证由国内那轮(有真实流量:同期 `chat_completions` 106 次)提供,两地配置与代码完全一致。

### 10.4 最终状态

```
                        国内                              海外
gate                    event=false capture=false         event=false capture=false
gateway                 2 副本 1/1,重启 0                2 副本 1/1,重启 0
consumer                24 副本 1/1                       24 副本 1/1
triggers                raw-body-lag + request-event-lag  同
HPA ScalingActive       True                              True
全集群非 Running pod    0                                 0
```

### 10.5 执行中新发现

- **`L-14`(新增,已登记入 RCA 遗留清单)**:SSE frame_ref 放大比实测。海外开闸窗口(4 小时)内 **218 个请求产生 10,947 条 raw_body 事件,放大约 50 倍**,其中 `external_ref / upstream_response` 占 10,436 条(95.3%)。而这批 frame_ref 正是最不可用的部分(聚合事件无 URI + 库中无 `aggregate_event_id`)。这实测印证了 §7.3 中"对失败流逐帧展开设上限或改紧凑存储"的必要性 —— 少量请求即可产生数百万行不可用数据。
- **`L-15`(提出后撤销)**:曾疑"海外 `request_events` 自 7-30 起无新数据入库"。经复查为**查询口径错误** —— 当时用 `occurred_at > now()-6h` 过滤(事件发生时间),而回补进度尚在 8-04 的事件,故为 0;`ingested_at` 实为当前时刻。实测海外 `request_events` 总量 23:19 的 185,045 → 01:45 的 234,268,**今晚新增 49,223 行**,事件时间已追到 `2026-08-04 21:52Z`,待消费约 6,000 条。海外与国内均在正常回补,该项不成立。
