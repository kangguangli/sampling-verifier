# 一次可复验的采样检查

## 1. 维护者给出四项信息

复制 [CPU 示例](../plans/cpu.json) 中的一项，也可用数组指定多组实验。下面这个最简配置既不依赖故障样例，也不用了解实现内部的块宽。

```json
{
  "algorithm": {"name":"cdf"},
  "domain": {"sizes":[32,4096,32768],"bits":25,"input":"fp32"},
  "budget": {"grid":1},
  "kernel": {"adapter":"torch","device":"cpu"}
}
```

- `algorithm` 选择正确性契约。对逆 CDF，可选的 `schedule` 指定逻辑模型的归约、扫描、转换和回退，见[计算步骤](schedule.md)。它用于生成输入，不能代替真机结果。
- `domain` 指定实际词表长度列表、二进制概率分母位数和输入类型。支持 fp32、fp16、bf16，概率行须归一化且各项精确可表示。CDF、Top-K、Top-P 另可设置 `representation` 为 `logits`。这时先生成概率，再转换为实际精度下的居中对数，按实收 logits 重算参考。在 `gumbel` 与 `counts` 中，用 `weights` 指定非零项的整数权重，每个在 1 到 8 之间。位置自动变化。
- `budget` 是此次检验接受的最大偏差。grid 为整数格点，tv_ppm 为百万分之一，1000 ppm 等于 0.1%。示例值用于发现边界差异。用于生产放行前需结合业务负载和模型质量单独标定。
- `kernel` 给出设备与本地适配器。只导入可信代码。内置 `torch` 运行普通浮点实现，参考答案另由 Lean 计算。自定义入口用 `module:function`。

## 2. 运行

```sh
python3 -m tools.audit run plans/cpu.json out/first --seed 17 --steps 32 --shrink 32
python3 -m tools.audit verify out/first
```

主机提供 Lean、Lake 和 Python 3.11+。引导搜索还需 Z3。运行真实算子要有对应的 PyTorch 和设备依赖。命令按需执行，输出目录必须是新目录。首条命令的退出码可在 report.json 中复查。

| 退出码 | 运行或评分结果 |
|---|---|
| 0 | 已测点满足声明的契约 |
| 1 | 输入、设备、产物或证明错误，不能按通过处理 |
| 2 | 存在硬约束失败、超预算或统计超限。查看具体类别 |
| 3 | 尚无确定失败，但存在超时、区间未决、未能落到合法域的模型解或不稳定重放 |

`verify` 成功返回 0 表示存档与复判一致。它会从数值记录重建反例证明，不加载外部设备适配器。SHA-256 用于检测归档漂移，不能独立证明运行来源。请保存源码版本、二进制摘要、设备与编译环境。

### 远程设备

```sh
python3 -m tools.audit prepare plans/ascend.json out/run --seed 17 --steps 150 --shrink 48
# 把同版 tools 目录和 out/run/plan.json 复制到设备工作区。
python3 -m tools.audit execute out/run
# 把 trace.jsonl 和 receipt.json 传回主机原目录。
python3 -m tools.audit finish out/run
python3 -m tools.audit verify out/run
```

在设备侧的工作区根目录执行第二步。它只需要 Python、PyTorch 和被测适配器。NVIDIA 示例在 [cuda.json](../plans/cuda.json)，Ascend 示例在 [ascend.json](../plans/ascend.json)。[TokenSpeed 适配器](../tools/targets.py) 按公开版本 [1dbb5ce7c](https://github.com/lightseekorg/tokenspeed/tree/1dbb5ce7ca15d2336f580cb77b9f53811701ec76) 的接口设计，依赖本机已有的内核包和原生库。CUDA 的链验证还会读取该版本的分派条件。对不支持的接口直接报错。设备注册和内部回退情况需要结合实测环境复核。

### 黑盒搜索与缩减

```sh
python3 -m tools.audit run plans/blind.json out/blind --blind --seed 17 --steps 4096 --shrink 128
```

`--blind` 完全关闭求解引导。搜索包括随机分割概率质量、归一化长尾、位置重排、质量转移、随机点与阈值邻域扰动。它不读取内核源码、分块宽度或期望错误 ID。引导模式另把求解器生成的逻辑行补零到声明的物理布局。所有实际观测都要重新评分。

每个词表大小先生成一个起点，再执行最多 steps 轮探索。搜索器根据候选与数学参考的差距维护一个小型输入集合，并继续从独立输入探索。Python 的分数只控制搜索方向。缩减在合法输入域内尝试缩短词表、合并质量、简化草稿与随机数。只有同一路径、同一类 Lean 违例且重复执行一致的简化样例才会标成缩减成功。没有保证找到全局最小反例。

频数实验预先安排全部分布，不按本轮观察结果筛选下一次实验。每个问题产生独立编号和种子。统计置信度以抽样独立同分布为条件，不能用来证明随机源的独立性。

## 3. 判断结果

| 算法 | 检查内容 |
|---|---|
| cdf | 严格越过随机点。GRID 为输出区间所需最小整数位移。越界和零概率项独立失败 |
| topk | K 由 k 指定，按值降序、下标升序打破并列。只对正概率候选计数 |
| topp | p 为以 2²⁴ 为分母的整数，省略时搜索。ties=prefix 取最短跨越前缀，ties=all 保留阈值处全部并列项 |
| minp | m 为以 2²⁴ 为分母的系数。multiply=exact 使用精确乘积，multiply=fp32 使用一次最近偶数舍入 |
| gumbel | 需要能指定每个活跃词的随机数。通过整数交叉幂比较赢家。grid 是使观测词可能成为赢家所需的最小逐坐标随机点改变量 |
| reject | 真实草稿概率 q，接受条件 u × q < p。首拒绝从正残差抽样，全接受后从 bonus 行抽样 |
| target | 点质量草稿，接受条件 u ≤ p。depth 指草稿数，验证宽度为 depth + 1 |
| counts | 面向内部随机源。samples 次抽样后检查禁用项及经验 TV，以 alpha_ppm 指定整组显著性 |

Top-P 与 Min-P 省略规则时分别使用 prefix 和 exact。部署接口使用不同规则时，在配置里显式给出。all 和 fp32 同时产生另一份理想规则的评分，保存在 ideal-grades.json。需要对已执行的同一批输入改变评分时，在首次 finish 时传入 `--contract FILE`。只允许覆盖预算、并列规则或阈值乘法，结果文件保留原始计划。已经评分的记录请复制原始 plan、model-*、trace 和 receipt 到新目录后操作。

筛选同时检查集合、阈值距离、归一化误差和总变差 TV。grid 在这里以 2⁻²⁴ 为单位度量候选与边界的距离。tv_ppm 同时约束 TV 与总质量误差。只返回掩码时，按原始权重在保留集合上重新归一来估计集合变化的影响，不能评价实际输出权重。logits 筛选必须提供输出权重。指数上下界使用[整数递推](../ExpInterval.lean)，[实数证明](../theory/Sampling/ExpBounds.lean)覆盖居中分数在 −64 到 0 的范围。若端点不能决定结果则标记 UNRESOLVED。

拒绝采样检查每个接受位置、首拒绝和最终输出。对过早或过晚的接受判定，按允许的实际分支检查后续分布，再取最坏位移。无法达到的分支、错误前缀和禁用词不受数值预算豁免。

频数检查使用每个活跃词和一个聚合的禁用集合。对计划中的所有分布与类别做 Hoeffding 联合界，再向外取整。区间下界超过预算才报统计超限，区间上界仍超过预算则为未决。实测禁用词直接失败。Lean 核验实际计数与经验 TV，Python 计算统计区间。

## 4. 接入已有算子

对 CDF 设置 `"interface":"sample"` 即可复用 `sample(probs, coins)`。每次接收一个 FP32 概率行 [1,V] 与一个 FP32 随机点 [1]，应返回同设备 int32 或 int64 向量 [1]。

通用形式是 `measure(problem, *, device, dtype, seed)`。返回带有 ids、mass 和非空 route 的字典。route 描述实际执行路径。输入中没有参考答案与预算。

- weights 为若干 [重复数,数值] 对。概率分母为 2⁴⁰。logit_ 前缀表示 0 为屏蔽，正值 v 对应 −(v−1)/2¹⁴⁹。两个噪声类任务使用原始整数比例。
- coins 的分母为 2²⁴，测试只覆盖 1 到 2²⁴−1。Gumbel 按活跃 ID 递增排列。拒绝采样的 chain 单独包含每步 p、q、draft、coin。param 依算法表示 k、p、m 或样本数。
- CDF 或 Gumbel 的 ids 为单个 ID 组成的列表。拒绝采样为已接受草稿和最后一个抽样词。筛选的 ids 严格升序，mass 与 ids 对齐，精确记录为实际概率乘 2¹⁴⁹ 的整数。也可以调用 `tools.adapters.filtered`。其余算法的 mass 为空列表。
- counts 返回各活跃词的计数，按 ID 递增，末项单独给出禁用集合的命中数。即使没有禁用词，也要保留末项 0。

## 5. 证据

保留完整输出目录。report.md 是摘要，report.json 记录预算与类别，trace.jsonl 保存每次变异的父问题及原始回执。measurements.jsonl 与 grades.jsonl 是送入 Lean 的精确问题和相应判定。每类确定失败会选一个代表，生成 evidence-*/Witness.lean。计数实验只为确定性的硬错误出具违例证明。模型证书位于 model-*。没有反例只能说明这次预算内未找到。

既有 TSV 可通过 `recorded` 接入，格式见[复验说明](validation.md)。除 prob 外，也支持 logit 的整数负分数，数值 d 表示 −d，范围 0 到 64。输入与输出前五列必须完全一致。
