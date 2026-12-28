# 运行一次采样验证

[项目首页](../README.zh-CN.md) · [English](workflow.md) · 简体中文

一次验证分三步。主机生成问题，设备运行采样器，主机再用 Lean 判定实际输出。三步可以在同一台机器完成，也可以只把执行步骤交给另一台机器。

## 选择示例配置

| 配置 | 验证内容 |
|---|---|
| [CPU 套件](../plans/cpu.json) | 使用 PyTorch 示例，覆盖八种契约 |
| [Logits](../plans/logits.json) | Top-K 和 Top-P，按实际舍入后的 logits 计算参考 |
| [NVIDIA CUDA](../plans/cuda.json) | 已安装的 TokenSpeed 内核，含两种验证链深度和原生 Gumbel 频数检验 |
| [Ascend](../plans/ascend.json) | 已安装的 TokenSpeed 概率抽样、筛选和目标模型链验证内核 |
| [盲测](../plans/blind.json) | CUDA 逆 CDF，不提供计算计划和已知失败输入 |

主机需要 Lean、Lake 和 Python 3.11+。使用求解器引导时，主机还需安装 Z3。执行机需要 Python 3.11+、PyTorch 和适配器依赖。在仓库根目录运行命令，每次实验使用新的输出目录。

## 定义契约和设备

将下面的例子保存为 `small.json`。同一份计划文件也可以用 JSON 数组指定多组实验。

```json
{
  "algorithm": {"name": "cdf"},
  "domain": {"sizes": [32, 4096, 32768], "bits": 25, "input": "fp32"},
  "budget": {"grid": 1},
  "kernel": {"adapter": "torch", "device": "cpu"}
}
```

| 字段 | 需要确定的内容 |
|---|---|
| `algorithm` | 采用哪种契约？逆 CDF 可添加[计算计划](schedule.zh-CN.md) `schedule`，用于生成模型反例。设备仍需逐个执行输入。 |
| `domain` | 哪些词表长度和数值合法？概率行以 `2^bits` 为分母，`bits` 为 24 到 40。概率之和须为 1，每项均须能用 `input` 指定的 `fp32`、`fp16` 或 `bf16` 精确表示。 |
| `budget` | 可选。省略或设为 `null` 进入[无预算观测](validation.zh-CN.md#无预算观测)。显式验收时，`grid` 以 2⁻²⁴ 为单位。筛选还需 `tv_ppm`，以百万分之一为单位约束总变差距离与归一化误差。 |
| `kernel` | 在哪台设备运行哪个函数？`torch` 使用普通 PyTorch 浮点运算，Lean 单独计算参考。只加载可信适配器。 |

对于 `cdf`、`topk`、`topp`，指定 `representation = logits` 后，正权重转为居中对数概率并按输入精度舍入，零权重被屏蔽。验证器按实收数值计算参考。[整数指数区间](../ExpInterval.lean)的[实数证明](../theory/Sampling/ExpBounds.lean)覆盖 −64 到 0 之间的居中分数。

对于 `gumbel` 和 `counts`，请用 `weights` 代替 `bits` 和 `input`，各正权重为 1 到 8 之间的整数。生成器会改变这些词的位置。每个词表都要能容纳所有正权重词。

## 本地运行

```sh
python3 -m tools.audit run small.json out/small --seed 17 --steps 32 --shrink 32
python3 -m tools.audit verify out/small
```

请查看 `out/small/report.md` 和[判定指南](validation.zh-CN.md)。发现问题时，审计可能返回 2。只要归档结论可重现，后续复验仍应成功。

## 在不同机器上分步运行

两台机器使用同一版本的验证器。下面用小型 CPU 例子说明文件传输步骤。有真实设备时，把 `small.json` 换成相应硬件的配置。

**在主机上**生成计划，保留完整输出目录。

```sh
python3 -m tools.audit prepare small.json out/staged
```

**在执行机上**，把同版 `tools/` 目录放在工作区根目录，把 `out/staged/plan.json` 放在相同的相对路径。从工作区根目录执行以下命令。这一步无需安装 Lean、Lake 或 Z3。

```sh
python3 -m tools.audit execute out/staged
```

**回到主机**，将执行机生成的 `trace.jsonl` 和 `receipt.json` 复制回原来的 `out/staged/` 目录。保留主机生成的 `plan.json` 和求解器产物。

```sh
python3 -m tools.audit finish out/staged
python3 -m tools.audit verify out/staged
```

若要对冻结的观测换一套评分规则，首次评分时使用 `finish out/staged --contract revised.json`。替换后的计划只能改预算、Top-P 并列策略和 Min-P 乘法规则。设备、适配器、输入域与其余算法参数必须保持一致。若已经评分，先将 `plan.json`、`model-*`、`trace.jsonl` 和 `receipt.json` 复制到新目录。

[配置校验器](../tools/problems.py)会检查输入字段。通过 `--timeout-ms` 设置每次 Z3 查询的超时时间，默认为 20,000 毫秒。

## 选择契约

| 名称 | 输入与判定规则 |
|---|---|
| `cdf` | 取累计质量严格越过随机点的首项，在概率轴上计算位移。 |
| `topk` | 保留正分数最高的 `k` 个词，并列时优先选择下标较小者。 |
| `topp` | `p` 是分母为 2²⁴ 的分子，省略时自动探索阈值。`ties = prefix` 取最短跨越前缀，`ties = all` 保留边界处全部并列项。 |
| `minp` | `m` 是分母为 2²⁴ 的系数分子。`multiply = exact` 比较精确乘积，`multiply = fp32` 将乘积舍入一次。 |
| `gumbel` | 对每个活跃词注入一个均匀随机点。用整数交叉幂比较赢家。预算约束让实测赢家成为可能所需的最大逐坐标随机点改变量。 |
| `reject` | 目标分布为 p、草稿分布为 q。候选位置满足 u × q < p 时接受，首拒绝后从正残差抽样，全接受后从 bonus 行抽样。 |
| `target` | 使用点质量草稿，候选位置满足 u ≤ p 时接受。两种链式契约的 `depth` 均表示草稿词数，验证宽度为 `depth + 1`。 |
| `counts` | 收集 `samples` 次抽样。若指定预算，需同时设置 `tv_ppm` 和整组显著性水平 `alpha_ppm`。省略则报告 99% 联合置信区间。位置相关性参见[随机流检查](streams.zh-CN.md)。 |

Top-P 和 Min-P 默认分别采用 `prefix` 和 `exact`。解读差异前请先让规则与实际算子一致。若采用 `all` 或 `fp32`，验证器还会按另一套 `prefix` 或 `exact` 规则对同一批输出评分，保存为 `ideal-grades.json`。只有声明的契约决定本次判定结果。

## 关闭求解器提示

下面的命令运行 NVIDIA 适配器。要在 CPU 上尝试同样的搜索，可把设备计划替换为 `small.json`。

```sh
python3 -m tools.audit run plans/blind.json out/blind --blind --seed 17 --steps 4096 --shrink 128
```

`--blind` 会关闭求解器引导。搜索器随机切分概率质量，构造归一化长尾，移动质量、改变词的位置并在边界附近扰动随机点。它不读取内核源码、块宽或期望的错误下标。引导模式还会将模型反例补零到多种物理布局。最终依据设备实测结果判定。

每种词表长度都有初始探针，之后每组最多执行 `--steps` 轮探索。Python 分数用于选择下一次变异的父样例，Lean 对实测结果评分。缩减时可以在合法域内缩短词表、合并质量和简化随机点。只有执行路径及 Lean 失败类别不变、复杂度下降且重复执行一致，才会标记缩减成功。所得反例仍可能继续缩小。

频数实验的比较集合事先确定，不会利用先前计数选择下一个分布。[统计判定](validation.zh-CN.md)以每个分布内的抽样独立同分布为前提。

## 接入已有算子

若已有逆 CDF 函数，可在 `kernel` 中设置 `"interface": "sample"` 和 `"adapter": "your_module:sample"`。每次调用 `sample(probs, coins)` 都接收 FP32 张量，形状为 `[1,V]` 与 `[1]`。请在同一设备返回形状为 `[1]` 的 `int32` 或 `int64` ID。

通用接口使用 `"adapter": "your_module:measure"`。函数 `measure(problem, *, device, dtype, seed)` 收到的问题中没有参考答案或预算。返回字典包含 `ids`、`mass` 和标记实际执行路径的非空字符串 `route`。

| 字段 | 编码 |
|---|---|
| `weights` | 每段为 `[重复数,数值]`。概率以 2⁴⁰ 为分母。对于 `logit_` 问题，0 表示屏蔽，正数 v 表示 −(v−1)/2¹⁴⁹。Gumbel 与频数实验使用整数权重比。 |
| `coins` | 分母为 2²⁴，分子为 1 到 2²⁴−1。Gumbel 按活跃 token ID 递增排列。链式验证中的最终随机点与接受随机点分开。 |
| `param` 和 `chain` | `param` 表示阈值、K、系数或样本数。`chain` 的每一步包含 `p`、`q`、`draft`、`coin`。 |
| `ids` | CDF 或 Gumbel 返回只含一个 ID 的列表。链式验证返回接受前缀以及最终抽样词。筛选返回严格递增的保留 ID。频数实验按活跃 ID 递增返回计数，最后再附上禁用集合的计数，即使为零也要保留。 |
| `mass` | 筛选时按 `ids` 对齐，把实际概率乘 2¹⁴⁹ 后精确记录为整数。可用 `tools.adapters.filtered` 完成转换。概率筛选允许用空列表表示只检查集合，logits 筛选必须提供权重。其他算法返回空列表。 |

可选的 [TokenSpeed 适配器](../tools/targets.py)按[版本 1dbb5ce7c](https://github.com/lightseekorg/tokenspeed/tree/1dbb5ce7ca15d2336f580cb77b9f53811701ec76)的接口设计。需要自行安装相应内核和原生库。CUDA 链验证会读取该版本的派发条件。Ascend 的 Top-K 和 Top-P 接收 logits。使用内部随机源的 CUDA Gumbel 内核请选 `counts`。更换版本时应查看所记录的路径并核实设备上的实际派发。
