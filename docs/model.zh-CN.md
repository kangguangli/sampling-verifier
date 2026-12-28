# 在两级逆 CDF 中搜索反例

[项目首页](../README.zh-CN.md) · [English](model.md) · 简体中文

如果采样器先减去前面各块的质量，再与块内前缀比较，请使用 `solve`。如果采样器将块前质量加到每个局部前缀上，请使用[计算计划](schedule.zh-CN.md)。两种算法的舍入顺序不同，可能选出不同的词。

## 运行有界搜索

安装 Lean 和 Lake，确保 `PATH` 中有 `z3`。在仓库根目录运行，每次使用新的输出目录。

```sh
lake build
lake exe samplecheck solve 8 4 25 1 out/demo
```

这条命令要求 8 个权重，每块 4 项，分母为 2²⁵，预算为一格。**所有权重和随机点都由求解器选择。** 查询没有预设峰值、错误 token、故障位置或分布族。

| `result.json` 中的状态 | 结论 |
|---|---|
| `CERTIFIED` | Lean 已核验具体的模型违例，包括参考和实际下标、位移及执行路径标志。 |
| `CERTIFIED_NO_SUPPORT` | Lean 已核验回退到词表末项时选中了权重严格为零的词。 |
| `UNSAT` | Z3 在编码域内报告无解。要将该结论推广到整个模型，还需证明编码覆盖全部行为。 |
| `UNKNOWN` | 搜索未能判定，可能由超时引起。 |

`query.smt2` 保存实际查询。找到并核验反例后，还会保存 `Witness.lean`、`proof.log` 和 `input.tsv`。可运行 `lake env lean out/demo/Witness.lean` 复查证书。不同 Z3 版本和种子可能产生不同结果。不想重新求解时，可以直接回放以下归档输入。

```sh
lake env lean examples/fallback/Witness.lean
lake exe samplecheck replay 4 25 1 16777214 0 0 16759668 17525 16777215 2 21 1
```

| 归档样例 | 词表长度 / 块宽 | 参考 → 模型 | 最小预算 | 执行时发生的情况 |
|---|---|---|---|---|
| [正增量丢失](../examples/fallback/Witness.lean) | 8 / 4 | 6 → 7 | 2 | 正增量在舍入中丢失，扫描回退到最后一个正权重词。 |
| [局部残差为零](../examples/zero-residual/Witness.lean) | 16 / 2 | 13 → 12 | 2 | 块前累计质量使局部目标变为零。 |
| [三格偏差](../examples/three-steps/Witness.lean) | 16 / 2 | 11 → 10 | 3 | 输出超出两格预算。 |

下标从零开始。路径标志用于解释原因，是否违例由支持集与位移检查决定。

## 命令和输入域

```text
samplecheck solve   SIZE TILE BITS BUDGET OUT [TIMEOUT_MS [SEED]]
samplecheck control SIZE TILE BITS BUDGET OUT [TIMEOUT_MS [SEED]]
samplecheck support SIZE TILE BITS OUT
samplecheck replay  TILE BITS BUDGET K W0 W1 ...
```

- `SIZE` 是逻辑词表长度。`TILE` 必须是能整除 `SIZE` 的 2 的幂。建议先从 4、8 或 16 个变量开始，再将[小规模反例扩展](validation.zh-CN.md)到设备词表。
- `BITS` 是分母指数 B，取 24 到 40。binary32 的有效精度仍为 24 位。
- `BUDGET` 是概率轴上允许的非负整数位移。`K` 是随机点分子，`replay` 后面的参数是各权重分子。
- `control` 保留输入约束，用精确参考替换选词规则。这个负对照应得到 `UNSAT`。`solve` 和 `control` 默认给 Z3 10,000 毫秒求解时间，默认种子为 0。

令 $M=2^{24}$、$D=2^B$、$Q=D/M$。求解器选择非负整数权重和随机点 $u=k/M$，满足

$$
\sum_i w_i=D,\qquad \operatorname{RN}_{32}(w_i/D)=w_i/D,\qquad 1\le k<M.
$$

每项权重为零或 binary32 正规数。分块模型算出的总量也必须精确等于 1，从而能单独研究选词过程中产生的误差。

## 采样器如何选词

1. 各块内将相邻项配对归约，每次加法都舍入到 binary32。
2. 从零开始，按从左向右的顺序累加块质量。选择累计质量首次严格大于 $u$ 的块。
3. 设该块前的累计质量为 $a$，将 $u-a$ 舍入到 binary32，得到局部目标。
4. 从左至右扫描块内元素，返回第一个前缀严格大于局部目标的词。若没有命中，则回退到块内最后一个正权重词。

非负增量使顺序前缀单调不减。因此只需比较前一前缀和当前前缀即可判定跨越。当精确前缀达到从同一起点计算的块末精确总量时，后续块内元素的权重均为零。

## 一次观测至少需要多少误差预算

令 $C_i=\sum_{j<i}w_j/D$、$c_i=\lceil M C_i\rceil$，则 token $i$ 对应半开格点区间 $[c_i,c_{i+1})$。给定随机点 $k$ 和返回下标 $i$，所需的最小整数预算为

$$
d(k,i)=\max(0,c_i-k,k+1-c_{i+1}).
$$

[位移等价定理](../Check.lean)说明 $d(k,i)>e$ 恰好等价于

$$
\sum_{j<i}w_j>(k+e)Q
\quad\lor\quad
\sum_{j\le i}w_j+eQ\le kQ.
$$

第二个条件含等号源于严格跨越规则。求解器对所有候选下标的违例条件取析取。Lean 重算参考、输出和位移，并证明反例存在。

### 搜索不可能的输出

```sh
lake exe samplecheck support 8 8 25 out/support
```

这个变体在块内漏选时保留词表最后一个下标。正常跨越要求正权重，因此零概率输出需要同时发生块内漏选和末项权重为零。求解器在这两个条件下搜索输入和随机点，限时 20 秒。

[归档反例](../examples/row-end/Witness.lean)中，该变体返回 7，回退到最后一个正权重词的规则返回 6。Lean 同时检查实际权重为零和参考区间为空。很小的正权重也可能没有覆盖任何离散随机点，所以仅凭区间为空不能判定支持集违例。

## 编码和证明范围

[Encode.lean](../Encode.lean) 使用无量词线性整数算术，中间值以 $1/D$ 为单位。设间距 $d=2^j$，其中 $j>0$，先计算 $\lfloor(x+d/2)/d\rfloor$，在 $x\bmod(2d)=d/2$ 时减一，最后乘回 $d$。这个过程实现最近偶数舍入。小于 $2^{24}$ 的整数间距为一，区间 $[2^{23+j},2^{24+j})$ 内的间距为 $2^j$。

对于可表示前缀 $a$ 和增量 $v\ge0$，舍入后的和至多为 $a+2v$，因为 $a$ 本身就是与精确和相距 $v$ 的候选值。因此局部前缀至多为 2。非负归约树节点和块间累计量均不超过约束规定的最终总量。这些性质解释了编码中 $2D$ 的中间值上限。

[Model.lean](../Model.lean) 独立地以 $2^{-80}$ 为单位，通过商、余数及其奇偶重算舍入。[Python 参考实现](../tests/reference.py)在每次运算后以 binary32 打包。下面的定理各有适用范围。

| 来源 | 覆盖范围 |
|---|---|
| [ReusableCDF](../ReusableCDF.lean) | 输出单调且下标合法时，边界检查等价于全格点检查。逐点预算还可以推出累计概率误差界。 |
| [Limits](../Limits.lean) 和 [Specialize](../Specialize.lean) | 在指定前提下给出单词与总变差误差界，并为每个边界只舍入一次的参考算法证明这些前提。 |
| [Floor](../Floor.lean) | 单个 24 位均匀随机数驱动的采样器存在量化下界。 |
| [Mathlib 理论项目](../theory/Sampling.lean) | 筛选、拒绝采样和 Gumbel 竞争的实数定理，以及 logits 使用的指数上下界。 |

核验具体反例无需信任 Z3 的浮点轨迹。SMT 编码的完备性和设备二进制与模型的等价性仍需另行证明。
