# 筛选边界与 Gumbel-Max

以下命令各自产生一个新的目录，保存 SMT-LIB 约束、求解结果和 Lean 证书。建议先在 CPU 上求解，再按需回放。所有数值样例均为合成输入。

```sh
lake exe samplecheck topk 4 2 out/k
lake exe samplecheck topp 4 out/p
lake exe samplecheck minp 3 12582912 out/m
lake exe samplecheck gumbel 2 10000000 out/g
python3 tools/selection_replay.py out/{k,p,m,g}/result.json --device cpu --adapter torch
```

这些搜索的目标是找到选择结果改变的输入。CERTIFIED_SENSITIVITY 说明两种明确的计算语义在该输入上给出了不同掩码。是否算实现缺陷，还要看算子约定采用哪种语义。求解默认限时 20 秒，可在输出目录后附加毫秒数和种子。超时返回 UNKNOWN。

## Top-K

给定 N 和 K，要求 0 < K < N。N 个未排序的非负分数以 2⁻²⁴ 为单位，精确和为 1。无需指定要发生并列的位置。排名按较大分数优先，同分时按较小下标优先。

[这个例子](../examples/topk/result.json)中，原始 FP32 值的前两名是位置 2 和 3。在比较前转为 BF16，位置 1 和 3 都变为 0.25，较小下标 1 取代了 3。若输入接口已声明为 BF16，必须以实际收到的 BF16 值建立参考。若承诺按 FP32 排名，则要检查内部是否存在有损转换。

## Top-P

给定 N，搜索非增、精确归一、可由 FP32 表示的二进制有理概率以及阈值。概率分母为 2²⁵，阈值分母为 2²⁴。目标是在精确前缀和 FP32 顺序累加之间找到保留集合的差异。当前项的左边界严格小于阈值时保留该项。零质量项不计入支持集。

[这个例子](../examples/topp/result.json)中，前 3 项的精确总和为 25165827 / 2²⁵，阈值为 25165828 / 2²⁵。精确结果仍需第 4 项。FP32 的前三项顺序和舍入到了阈值上，因而只保留前三项。若重新归一化，两种分布的 TV 差等于被去掉的那一项，约 25%。这是一条特定构造输入上的条件性结论。

若被测算子从 logits 开始，转换成 log 概率后要用实际输入的位模式重算 Softmax 参考。直接拿概率行的证书判定 logits 实现可能出错。

## Min-P

给定 N 和阈值分子 m，1 ≤ m ≤ 2²⁴。输入按概率降序，和为 2²⁴，最大值是首项。比较精确的 m × max(p) / 2²⁴ 与乘积先按 binary32 舍入再筛选的结果，保留条件为大于等于阈值。

[这个例子](../examples/minp/result.json)中 m / 2²⁴ = 0.75。以 2⁻²⁴ 为单位，数学阈值为 5033162.25，FP32 阈值为 5033162。最后一项恰好等于舍入阈值。因此它会在规定 FP32 乘法的实现中被保留。

## Gumbel-Max

两个 token 的权重比为整数 r:1，2 ≤ r ≤ 8。两个随机数分别取自 1..2²⁴−1 除以 2²⁴。搜索同时改变两个随机点，比较原始值和加下限 1 / FLOOR_DEN 之后的赢家。按较小下标打破平局。

对正数 u、v < 1，第二个 token 胜出等价于 u < vʳ。可以把这个条件写成整数不等式，避免在 SMT 中近似 log。实数等价关系由 [second_wins](../theory/Sampling/GumbelRace.lean) 证明。

[这个例子](../examples/gumbel/result.json)取 r = 2、u = 1 / 2²⁴、v = 5305 / 2²⁴。在 u 上应用 10⁻⁷ 的下限后，赢家由 1 变为 0。只说明给定随机点对截断敏感。没有证明设备 RNG 能生成这对随机点，也没有量化完整分布的偏差。

## 拒绝采样

`lake exe samplecheck reject out/r` 搜索双词分布的候选概率 p、草稿概率 q 和接受随机数 u。三者都在 24 位网格上。严格的比较规则为 u × q < p。因 p 可精确表示，只有精确乘积低于 p 而舍入到 p 时才可能改变判定。约束根据 p 下方的浮点间距构建半个 ULP 的区间，包含偶数舍入的并列条件。Lean 用实际乘法和舍入复判。

在[归档输入](../examples/reject/Witness.lean)中，以 2²⁴ 为分母，p、q、u 的分子依次为 902113、14433340、1048610。精确乘积在 2⁻⁴⁸ 单位下只比阈值小 8。精确比较接受，FP32 比较拒绝。是否超过预算还要结合后续抽样结果判断。

## 接入真实实现

`tools/selection_replay.py` 接受 `--adapter module:function`。函数接收 (family, values, parameter)，返回与输入同设备同形状的布尔向量。Top-K 对应分数和 K，Top-P、Min-P 对应概率和阈值，Gumbel-Max 对应两个给定随机数和 (ratio, floorDen)。自定义适配器只在本地执行受信任代码。

脚本对照 result.json 中随证书归档的两种掩码，报告实际结果与哪一个一致。复核证书可使用 `lake env lean examples/topp/Witness.lean`。修改输入必须重新生成并检查证书。生产实现如果不能注入 coin，就单独评估支持集、频数和置信区间。
