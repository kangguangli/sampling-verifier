# 检查跨位置的采样频率

[项目首页](../README.zh-CN.md) · [English](streams.md) · 简体中文

每次返回的 token 都合法时，采样器仍可能过度偏向第一名，或在相邻位置给出相关的随机结果。这项审计固定 logits，测量首位 token 的出现频率和两种距离的重复率。它直接调用 TokenSpeed 注册后端的 `sample`，无需启动服务或加载权重。

## 运行实验

第一步在已安装 TokenSpeed 及采样依赖的 NVIDIA 机器上执行，使用独立 Python 进程和一张可见卡。适配器采用自动数值模式与标准拒绝采样，记录实际后端类、预热后的 Python 调用路径、模块哈希、设备及依赖版本。另行保留源码版本和编译产物。

```sh
python3 -m tools.streams execute plans/streams.json out/streams
```

将整个输出目录复制到有 Lean 的主机，在仓库根目录执行以下命令。

```sh
lake build samplecheck
python3 -m tools.streams finish out/streams
python3 -m tools.streams verify out/streams
```

`finish` 在声明的过滤规则下发现支持集不一致或统计异常时返回 2。即使归档里存在异常，`verify` 只要重现了结论就会返回 0。执行回执绑定计划和 `tokens.jsonl`。复核只重算计数和 Lean 证书，不调用设备。

## 读懂配置

[示例计划](../plans/streams.json)在 1,024 词表中使用 128 个互异的有限 logits。排名从 0 开始，编号 `start + stride × i` 的 token 对应 logit 为 `−i / 2^bits`，其余项被屏蔽。稠密输入可设 `start = 0`、`stride = 1`、`active = vocab`。温度为一，输入可由 FP32 精确表示。

每个目标指定后端、随机流和过滤规则。随机流开关适用于两个 FlashInfer 后端，其他后端用 `batch`。每个过滤配置依次指定 Top-K、Top-P 和 Min-P。用 −1 关闭 Top-K。转换为 FP32 的阈值必须位于 24 位格点。对 Sonic，未设 Top-K 且启用其他过滤时，本测试要求活跃项最多 128 个。适配器拒绝不支持的组合。

| 规则 | 计算 Top-P 时的归一化分母 |
|---|---|
| `sequential` | Top-K 集合内的质量 |
| `joint` | 全部活跃项的质量，再将结果和 Top-K 取交集 |

示例按照 [TokenSpeed 的 FlashInfer batch 调用](https://github.com/lightseekorg/tokenspeed/blob/afcaac935406d2e934d809121ce85a2dbb3cfe81/python/tokenspeed/runtime/sampling/backends/flashinfer.py#L692-L701)指定联合过滤，其他示例目标指定顺序过滤。两个过滤条件同时生效时，报告用相同输出计算另一规则的 `alternative`。只有声明的规则参与告警。`order_sensitive` 表示两种参考支持集不同。

## 解读结果

每个不同请求种子保持相同槽位和 logits，分别读取 `position`、`position + 1` 和 `position + lag` 三个位置，形成一个三元组。实验不会把抽样结果送回语言模型。

设 r = exp(−1 / 2^bits)，保留 h 项，它们的概率之比为 1、r、…、r^(h−1)。第一名概率为 (1−r)/(1−r^h)。两次独立抽样结果相同的概率为 (1−r)(1+r^h)/((1+r)(1−r^h))。[StreamCheck.lean](../StreamCheck.lean) 用指数区间复核截断点两侧，给出两个理论概率的 ppm 区间，并判定记录计数的偏离程度。

- `first` 统计第一个位置返回第一名的次数。`adjacent` 和 `separated` 分别统计相距 1 和 `lag` 时同一个 token 出现的次数。
- `outside` 统计三个位置落在声明支持集之外的 token 总数。解释差异时需结合过滤策略和距阈值的距离。
- `alerts` 使用双侧 Hoeffding 界。每份计划的整组误报概率上限为 1%，对三个事件及全部计划内的过滤顺序比较进行校正。每个种子在每个事件上只计一次。统计解释假设不同种子的试验相互独立。同一对位置之间的独立性正是待检验的对象。

例如关闭 Top-K、Top-P 设为 0.5 时，示例计划保留 49 项。独立重复率在 20,656 到 20,657 ppm 之间。相邻和远距两组重复率应分别和同一区间比较。只检查支持集会漏掉合法 token 之间的异常重复。

证书复核参考计算和给定计数下的统计判定。Python 将计数绑定到原始输出。出现告警需要进一步排查。未触发告警也不能证明一般独立性、精确采样或编译后二进制等价。
