# 写算子前先检查采样设计

[项目首页](../README.zh-CN.md) · [English](schedule.md) · 简体中文

用**计算计划**描述分块逆 CDF 采样的算术步骤。可以模拟某个随机点，证明固定输入行下所有随机点都满足预算，也可以让求解器寻找违规输入。验证已有实现时，如果不了解内部计算顺序，可以直接做[黑盒验证](workflow.zh-CN.md)。

安装 Lean 和 Lake 后，在仓库根目录运行以下命令。只有搜索步骤需要 Z3。

## 对照两种回退规则

[五项权重](../examples/grid/weights.json)用整数分子表示，分母是 2²⁵。下面比较[当前块最后一个正权重词](../examples/grid/plan.json)与[整行最后一个下标](../examples/grid/row-end.json)两种回退规则。

```sh
lake build
lake exe samplecheck cover examples/grid/plan.json examples/grid/weights.json out/positive
lake env lean out/positive/Witness.lean
```

`ALL_COINS` 表示 Lean 已证明，对每个整数 `1 ≤ k < 2²⁴`，返回项的原始权重都为正，且所需位移不超过预算。

```sh
lake exe samplecheck cover examples/grid/row-end.json examples/grid/weights.json out/row-end
```

这次运行返回退出码 2，输出包含 `status = CERTIFIED` 和 `verdict = NO_SUPPORT`。在最大的合法随机点上，块总量越过了目标，但块内最后一个舍入前缀恰好等于目标。回退选中了 token 4。它的权重为零，即使允许一格位移也不能通过。

要查看这个点的轨迹，可以每行写一个 JSON 对象。独立的 `cover` 命令只需要权重数组，`simulate` 还需要随机点分子 `k`。

```sh
printf '%s\n' '{"weights":[33554428,1,1,2,0],"k":16777215}' > rows.jsonl
lake exe samplecheck simulate examples/grid/row-end.json rows.jsonl
```

轨迹包含 `observed`、`reference`、`gap`、`block`、`fallback` 和 `status`。将 `total` 除以 2ᴮ、`target` 除以 2⁽ᴮ⁺²⁴⁾，即可还原实际数值。

## 描述计算过程

独立计划的全部字段都要填写。下面采用单位目标以缩小求解规模，保存为 `unit-plan.json`。

```json
{
  "size": 5, "tile": 5, "bits": 25,
  "input": "fp32", "cast": "fp32", "reduce": "fp32", "scan": "fp32",
  "reduction": "tree", "prefix": "linear", "target": "unit",
  "fallback": "row_end", "budget": 1
}
```

| 字段 | 含义 |
|---|---|
| `size`、`tile` | 词表长度和块宽。块宽从 1 到 `size` 均可，尾块不足时只处理剩余项。 |
| `bits` | 分母指数 B，取 24 到 40。所有分子都是非负整数，总和为 2ᴮ。 |
| `input`、`cast` | 每个概率都必须能用 `input` 精确表示。采样器接收后再转到 `cast`。 |
| `reduce`、`scan` | 块总量和块内前缀使用的类型。每个阶段转换操作数，每次相加后舍入。 |
| `reduction`、`prefix` | `linear` 从左到右相加。`tree` 对相邻项配对求和，未配对的尾项直接进入下一层。每个树形前缀仅对自己的元素做归约。 |
| `target` | `unit` 直接使用 k/2²⁴。`scaled` 将它乘以计算所得总量，乘积按 FP32 舍入一次。 |
| `fallback` | 块内漏选时，`last_positive` 取该块转换后最后一个正权重词，`row_end` 取词表最后一个下标。 |
| `budget` | 可选，表示概率轴上允许的最大整数位移。支持集检查始终生效。 |

四个精度字段均可选 `fp32`、`fp16` 和 `bf16`。模型按最近值舍入，正好处于中点时取偶数，包含 FP16 次正规数。输入为有限非负概率。模型保留次正规数，未覆盖 NaN 或硬件次正规数清零模式。

块总量按 `reduce` 精度从左向右累加，选择累计质量严格越过目标的首块。若未越过目标，则选最后一个质量为正的块。若全部块质量都舍入为零，解释器从第零块开始。

采样器把块前累计质量转为 `scan` 精度，与各个块内前缀相加并舍入，返回第一个转换后权重为正且前缀严格越过目标的词。[两级模型](model.zh-CN.md)先从目标减去块前质量。两种算法在实数运算中等价，有限精度下的舍入结果可能不同。

## 推导一行输入的最大偏移

省略 `budget` 或设为 `null` 时，`cover` 检查输出不变的每个非空随机区间的两端，优先报告零权重输出。若支持集始终合法，Lean 证明所有合法随机点上的偏差上界，并给出达到该上界的随机点。结果保存在 `result.json` 的 `max_grid` 和 `k`，只适用于这行权重和这个计算计划。

此时 `simulate` 将数值偏差标为 `DEVIATION`。`synthesize` 在多行之间找偏差，先最大化候选行内的偏移，再用剩余求解时间寻找更大偏移。若发现支持集违例则停止。这个证书给出跨行最坏值的下界，后续求解超时也不能把它当成上界。

## 在有界域内搜索所有权重

```sh
lake exe samplecheck synthesize unit-plan.json out/search 20000 17
```

最后两个参数分别是 Z3 的超时毫秒数和种子。编译器生成无量词线性整数约束。只要返回了零权重项，或位移超出预算，就构成违例。对缩放目标，编译器用 `k` 的 24 个比特选择总量的常数倍，使舍入前的乘积保持精确。

若得到 `CERTIFIED`，可用结果中的数值字段重新生成证书。

```sh
lake exe samplecheck reprove out/search out/rechecked
```

`synthesize` 找到已验证反例或求解器报告 `UNSAT` 时都返回 0，需查看 `result.json` 区分二者。`UNKNOWN` 返回 3，可能由超时引起。输入非法或证书失败返回 1。求解器的无解或未决结果都不能替代 Lean 的全称证明。

## 怎样覆盖未逐点运行的随机数

输入固定后，[Schedule.lean](../Schedule.lean) 构造一棵决策树，每个分支比较同一个单调目标与常数阈值。不同位置的舍入前缀可以倒退，证明只要求目标随随机点单调。

[GridCover.lean](../GridCover.lean) 证明 FP32 目标舍入单调。验证器逐个检查分割点两侧的相邻值。同一叶子区间内的所有随机点返回相同 token。该词权重为正且区间两端满足位移预算，就能证明区间内的所有点满足约束。

[示例证书](../examples/grid/Witness.lean) 将 `Schedule.all_coins` 用于一行输入和一个计算计划。其他权重、运算顺序和设备二进制需要各自的证据。
