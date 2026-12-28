# Sampling Verifier

给定分块方式、输入精度和误差预算，搜索有限精度采样中违反规格的概率行。工具按需运行，既可以只检查一个数学模型，也可以回放外部采样算子的输出。

主求解器搜索两级逆 CDF。**每个权重和随机点都是求解变量。** 输入不需要预选峰值位置、分布族、错误 token 或具体故障分支。

## 一条命令检查实测结果

从 [CPU 示例](plans/cpu.json) 开始，填写算法、合法输入域、误差预算和适配器。主机需要 Lean 4.35、Python 3.11+。引导搜索使用 Z3，执行示例需要 PyTorch。输出目录必须不存在。

```sh
python3 -m tools.audit run plans/cpu.json out/cpu
python3 -m tools.audit verify out/cpu
```

第一条命令会有意探测精度边界，发现超限时返回 2。请查看 `out/cpu/report.md`。第二条在本地重建每一步问题和 Lean 证书，不调用设备。成功代表存档可复验，报告保留原始失败。

| 想做的事 | 入口 |
|---|---|
| 关闭求解引导，只靠输入域和黑盒反馈发现问题 | `python3 -m tools.audit run plans/blind.json out/blind --blind --steps 4096` |
| 使用已安装的 TokenSpeed 测真实设备 | [CUDA 配置](plans/cuda.json) · [Ascend 配置](plans/ascend.json) |
| 在主机求解，在另一台机器执行 | [分阶段工作流、适配器和判定规则](docs/workflow.md) |
| 回放已有的输入和 token 记录 | `python3 -m tools.audit recorded input.tsv observed.tsv out/replay --grid 1 --label baseline` |
| 核验固定概率行的每一个合法随机点 | [模型配置与全随机点证明](docs/schedule.md) |

## 固定输入的全随机点证明

```sh
lake exe samplecheck cover examples/grid/plan.json examples/grid/weights.json out/covered
lake exe samplecheck cover examples/grid/row-end.json examples/grid/weights.json out/failed
```

两份计划只改变扫描漏选后的返回规则。第一份证明 16,777,215 个合法随机点全部符合支持集与一格位移预算。第二份找到第 4 项概率为零却被选中的反例。两条命令均保存可复核的 `Witness.lean`。范围限于**给定权重和计算模型**，没有宣称硬件二进制等价或任意权重都正确。

## 五分钟内复验

安装 [Lean 与 Lake](https://lean-lang.org/install/) 和可执行的 Z3。工具链由 `lean-toolchain` 固定。开发时使用 Lean 4.35.0 和 Z3 5.5.0。核心模型与证书不依赖 Python、Mathlib 或 GPU。

```bash
lake build
lake exe samplecheck solve 8 4 25 1 out/demo
lake env lean out/demo/Witness.lean
```

这条命令给求解器 8 个权重，每块 4 个，权重分母为 2²⁵，允许一格位移。随机数 k/2²⁴ 中的 k 同样未知。输出目录必须是新目录。搜索的结果与 Z3 版本、参数和超时有关。

| 结果 | 可以得出的结论 |
|---|---|
| CERTIFIED | Z3 给出了候选，Lean 重新执行了模型，并通过内核验证输入合法、实际输出、参考输出、路径与预算违例 |
| UNSAT | 该次有限域编码内，求解器报告无解。没有 Lean 的全域无反例证明 |
| UNKNOWN | 例如超时。没有肯定或否定结论，命令返回 3 |

每次搜索保存 `query.smt2` 和 `result.json`。核验通过的候选还会保存 `Witness.lean`、`proof.log` 和可交给外部算子的 `input.tsv`。无须重新求解即可检查已归档的证明。

```bash
lake env lean examples/fallback/Witness.lean
lake exe samplecheck replay 4 25 1 16777214 0 0 16759668 17525 16777215 2 21 1
```

这个例子中，给定随机点对应的参考位置为 6，模型在块内逐项累加时丢失了正增量，最后回退到位置 7。其最小容差为 2 格。位置编号从 0 开始，格点度量沿概率轴计算。

## 单独搜索零概率输出

当块总量越过随机点，块内前缀却没有越过时，有些实现会保留初始输出。下面的模型把初始值设为词表末项。求解器搜索能让它返回零权重项的输入。此项检查独立于位移预算。

```sh
lake exe samplecheck support 8 8 25 out/support
lake env lean out/support/Witness.lean
```

[归档证书](examples/row-end/Witness.lean)中，末项 7 的概率为零。Lean 证明任何整数随机点都不属于该项的参考区间，指定随机点却会让模型返回 7。改为取当前块最后一个正权重项时，这个例子返回 6。真实设备的加法次序、比较规则和漏选处理仍要单独核对。

## 筛选、Gumbel-Max 与拒绝采样

另有五种有界搜索，分别隔离比较前的 BF16 转换、FP32 前缀舍入、FP32 阈值乘法、随机数下限和接受乘积的舍入。具体参数、适用前提与外部回放接口见[边界实验](docs/selection.md)。

```sh
lake exe samplecheck topk 4 2 out/k
lake exe samplecheck topp 4 out/p
lake exe samplecheck minp 3 12582912 out/m
lake exe samplecheck gumbel 2 10000000 out/g
lake exe samplecheck reject out/r
```

## 选择要验证的范围

```text
samplecheck solve   SIZE TILE BITS BUDGET OUT [TIMEOUT_MS [SEED]]
samplecheck control SIZE TILE BITS BUDGET OUT [TIMEOUT_MS [SEED]]
samplecheck support SIZE TILE BITS OUT
samplecheck replay  TILE BITS BUDGET K W0 W1 ...
samplecheck check   INPUT.tsv OBSERVED.tsv BUDGET
```

- SIZE 是逻辑词表长度。TILE 是整除 SIZE 的 2 的幂。建议先从 4、8、16 个变量开始。大词表直接编码可能很慢。
- BITS 为 24 到 40。每个权重是非负整数除以 2ᴮᴵᵀˢ，必须能由 binary32 精确表示。精确和与分块计算的 FP32 总和都要求为 1。这能把总量归一化和抽样过程分开。
- BUDGET 是允许的非负整数位移。这里不设置生产默认值。输入随机点满足 1 ≤ k < 2²⁴。
- `control` 把选词规则替换为精确参考，保留输入约束并查询相同的预算违例。默认超时 10,000 毫秒，种子 0。超时只约束 Z3 求解。

| 归档样例 | 逻辑形状 | 参考 → 模型 | 最小容差 | 观测到的行为 |
|---|---|---|---|---|
| [fallback](examples/fallback/Witness.lean) | 8 × 每块 4 | 6 → 7 | 2 | 正增量丢失，回退到最后一个正权重 |
| [zero-residual](examples/zero-residual/Witness.lean) | 16 × 每块 2 | 13 → 12 | 2 | 块间前缀使局部残差为零 |
| [three-steps](examples/three-steps/Witness.lean) | 16 × 每块 2 | 11 → 10 | 3 | 超过两格预算 |

这些行为按求解后的执行轨迹归类。残差为零或者触发回退本身都不足以判定错误。

## 回放真实设备

外部回放只需 Python 3.11+ 和匹配设备的 PyTorch。使用受信任的本地模块，提供 `sample(probs, coins)`。输入是同一设备上的 FP32 矩阵 [B,V] 与 FP32 向量 [B]，输出须为同设备的 int32 或 int64 向量 [B]。测试适配器应自行确认实际派发到了指定实现。把下面的 `torch` 换成 `your_adapter:sample` 即可调用定制算子。

```bash
python3 tools/expand.py examples/fallback/result.json --tile 1024 --radius 16 > probes.tsv
python3 tools/replay.py probes.tsv observed.tsv --device cpu --sampler torch
lake exe samplecheck check probes.tsv observed.tsv 1
```

切换到 NVIDIA 或 ROCm 设备时，把设备指定为 `cuda:0` 并选择新的输出文件。示例 `torch` 使用 cumsum 和 searchsorted，未安装对应设备时会明确失败。三个补零布局保留原有逻辑权重与顺序，但实际归约树和执行结果可能改变。设备返回值必须重新判定。

检查器按行校验原始问题、格点数量与权重，拒绝漏行、额外行和输入漂移。若存在越界、零权重或超预算结果，返回码为 2。某个设备上测得一个失配，不能推出其他设备或所有批量也出现同样失配。

## 数学模型与证据

[模型说明](docs/model.md) 给出舍入、合法域、区间和证明边界。[按需验收说明](docs/validation.md) 给出阈值选择与证据记录方式。

```bash
./verify.sh
```

此命令重放核心模块和归档证明，并调用独立的 Python binary32 参考器进行交叉验证。未安装 Z3 或 PyTorch 时分别跳过相应的动态测试，请检查测试摘要。只在需要验证新算法、精度、布局或实现时手动运行。

可选的 [theory](theory/) 子项目使用 Mathlib 处理实数规格，包含温度缩放与 Softmax、稳定 Greedy/Top-K、Top-P、Min-P、CDF、拒绝采样和有界 Gumbel 噪声。首次使用时先准备 Mathlib 缓存。

```bash
(cd theory && lake exe cache get)
./verify.sh --theory
```

实数规格、FP32 模型、SMT 编码和设备执行是独立的证据层。完整的浮点实现证明及 SMT 编码完备性仍未建立。
