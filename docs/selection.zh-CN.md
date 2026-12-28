# 检验数值边界附近的采样决策

[项目首页](../README.zh-CN.md) · [English](selection.md) · 简体中文

很小的舍入误差就可能改变保留的候选集合。本篇关注**哪一步数值计算改变了选择**。[验证工作流](workflow.zh-CN.md)再按被测算子的实际契约判断是否违规。

## 运行五种搜索

在仓库根目录运行，需要 Lean、Lake 和 Z3。每条命令使用新的输出目录。可以在输出目录后依次附加 `TIMEOUT_MS` 和 `SEED`，默认值为 20,000 毫秒和 0。

```sh
lake exe samplecheck topk 4 2 out/k
lake exe samplecheck topp 4 out/p
lake exe samplecheck minp 3 12582912 out/m
lake exe samplecheck gumbel 2 10000000 out/g
lake exe samplecheck reject out/r
```

`CERTIFIED_SENSITIVITY` 表明 Lean 已核验两种计算方式在同一输入上产生不同的掩码。是否属于缺陷，取决于接口承诺的计算语义。结果目录保存查询和求解结果。已核验的样例还包含 `Witness.lean` 和 `proof.log`。

下面使用归档输入。重新搜索可能得到不同的反例。所有 token 下标均从零开始。

## Top-K 中的舍入并列

`topk N K` 让求解器选择 N 个未排序的非负分数，单位为 2⁻²⁴，总和为 1。搜索要求 `0 < K < N`。数值大者优先，并列时下标小者优先。

[归档样例](../examples/topk/result.json)中，FP32 前两名为 2 和 3。排名前转成 BF16 后，1 和 3 都等于 0.25，因此 1 取代 3。如果接口本来接收 BF16，就应根据实收的 BF16 输入计算参考。如果接口承诺按 FP32 排名，则需要检查内部是否存在有损转换。

## Top-P 的半格差异如何改变四分之一概率质量

`topp N` 搜索按非增顺序排列、分母为 2²⁵ 的概率和分母为 2²⁴ 的阈值。各概率都必须能用 binary32 精确表示。保留一个正权重词的条件是该词**之前**的累计质量严格小于阈值。

[归档样例](../examples/topp/result.json)中，前三项之和为 25,165,827 / 2²⁵，阈值为 25,165,828 / 2²⁵。精确前缀还差 2⁻²⁵，因此要保留第 4 项。FP32 顺序相加却把前缀舍入到了阈值，导致第 4 项被丢弃。重归一后，总变差距离等于被丢弃的质量，约为 25%。

若实现要求保留边界处全部并列项，可以在验证配置里指定 `ties = all`。这个求解示例使用最短跨越前缀。如果设备接收 logits，请按实际舍入后的 logits 重新计算参考分布。

## Min-P 的阈值乘积舍入

`minp N M_NUM` 使用的系数为 `M_NUM / 2²⁴`，其中 `1 ≤ M_NUM ≤ 2²⁴`。求解器选择按降序排列、总和为 2²⁴ 的权重。正权重词的概率大于等于最大概率与系数的乘积时，保留该词。

[归档样例](../examples/minp/result.json)中，系数为 0.75。以 2⁻²⁴ 为单位，精确阈值为 5,033,162.25，FP32 阈值为 5,033,162。最后一个词恰好等于舍入后的阈值。若契约规定采用 FP32 乘法，保留它符合预期。

## Gumbel-Max 的随机数下限

`gumbel RATIO FLOOR_DEN` 比较权重比为 $r:1$ 的两个词，整数 $2\le r\le8$。搜索变量是两个大于零、小于一的 24 位随机点 $u,v$。对照算法为两者设置 `1 / FLOOR_DEN` 的下限。并列时选择 token 0。

[实数定理](../theory/Sampling/GumbelRace.lean)证明第二个词获胜当且仅当 $u<v^r$。求解器由此可以直接比较整数幂，无需近似对数。

[归档输入](../examples/gumbel/result.json)为 $r=2$、$u=1/2^{24}$、$v=5305/2^{24}$。设置 10⁻⁷ 的下限后，赢家从 1 变成 0。真实设备的随机流能否产生这对值，以及完整分布的误差有多大，仍需单独验证。

## 拒绝采样的严格比较

`reject` 在 24 位网格上搜索目标概率 $p$、草稿概率 $q$ 和接受随机点 $u$。对于严格规则 $u q < p$，精确乘积略低于 $p$ 却舍入到 $p$ 时，接受判定会翻转。约束使用 $p$ 正下方的浮点间距，并处理最近偶数舍入的并列情形。Lean 重新执行乘法和舍入。

[归档样例](../examples/reject/Witness.lean)里，$p,q,u$ 的分子依次为 902113、14433340、1048610。精确乘积仅比阈值低 8 个 2⁻⁴⁸ 单位。精确比较会接受，FP32 比较会拒绝。完整链验证还会检查已接受前缀和最终抽样。

## 回放掩码

下面的示例需要 Python 3.11+ 和 PyTorch。只使用已生成证书的结果文件。也可替换为前面得到的 `out/k/result.json` 等文件。

```sh
python3 tools/selection_replay.py examples/topk/result.json examples/topp/result.json examples/minp/result.json examples/gumbel/result.json examples/reject/result.json --device cpu --adapter torch
lake env lean examples/topp/Witness.lean
```

通过 `--adapter module:function` 接入自定义 `select(profile, values, parameter)`。返回值是与 `values` 同形状、同设备的布尔张量。脚本会对照归档中的两套掩码。

| `profile` | `values` | `parameter` | 掩码含义 |
|---|---|---|---|
| `topK` | 分数 | K | 选中的词 |
| `topP` | 已排序概率 | 概率阈值 | 保留的词 |
| `minP` | 已排序概率 | 系数 | 保留的词 |
| `gumbel` | 两个均匀随机点 | `(ratio, floor_den)` | 获胜者 |
| `reject` | `[p, q]` | 接受随机点 | `[accept, reject]` |

对于仅使用内部随机源的设备，请采用[频数契约](validation.zh-CN.md)。固定随机点比较要求适配器能注入这些随机数。
