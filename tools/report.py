"""Produce human-readable evidence from Lean's judgments and device receipts."""

from collections import Counter

from tools.distribution import assess_counts
from tools.problems import FILTERS, entries, measure_input, width
from tools.search import cost

PASS = {"EXACT", "WITHIN", "MEASURED"}


def summarize(jobs, grades, ideal):
    findings = False
    incomplete = False
    proofs = []
    reports = []
    pos = 0
    comparisons = sum(
        len(rows)
        for job, _, rows in jobs
        if job["config"]["algorithm"]["name"] == "counts"
    )
    for j, (job, device, rows) in enumerate(jobs):
        config = job["config"]
        kind = config["algorithm"]["name"]
        local = grades[pos : pos + len(rows)]
        alt = [ideal[i] for i in range(pos, pos + len(rows)) if i in ideal]
        pos += len(rows)
        if not rows:
            raise ValueError("empty measurement group")
        categories = Counter()
        primary = Counter()
        samples = []
        failures = {}
        unstable = []
        for i, (r, g) in enumerate(zip(rows, local, strict=True)):
            status = g["status"]
            ans = r["answer"]
            if status == "MEASURED":
                active = [w for _, w in entries(r["problem"]["weights"])]
                stats = assess_counts(
                    [*active, 0],
                    ans["ids"],
                    comparisons=comparisons,
                    **config["budget"],
                )
                if not 0 <= g["tv_ppm"] - stats["tv_ppm"] <= 1:
                    raise ValueError("statistical TV mismatch")
                samples.append({"index": i, **stats})
                status = "STAT_" + stats["status"]
                if stats["status"] == "OVER":
                    findings = True
                if stats["status"] == "INCONCLUSIVE":
                    incomplete = True
            elif status == "UNRESOLVED":
                incomplete = True
            elif status not in PASS:
                findings = True
                failures.setdefault(status, []).append(i)
            categories[status] += 1
            if r["phase"] not in ("shrink", "repeat"):
                primary[status] += 1
            if r["phase"] == "repeat" and rows[r["parent"]]["answer"] != ans:
                unstable.append(i)
                incomplete = True
        if job["solver"]["status"] == "UNKNOWN" or job["solver"].get("admitted") == 0:
            incomplete = True
        witnesses = []
        for status, indices in failures.items():
            # A shrinking proposal counts as a reduction only if it is
            # confirmed in the same route and class as its original input.
            first = indices[0]
            chosen = max(indices, key=lambda i: (local[i]["gap"], local[i]["tv_ppm"]))
            reduced = False
            if (
                rows[-1]["phase"] == "repeat"
                and not unstable
                and local[-1]["status"] == status
            ):
                candidate = rows[-1]["parent"]
                parent = candidate
                while rows[parent]["phase"] == "shrink":
                    parent = rows[parent]["parent"]
                if (
                    candidate != parent
                    and local[parent]["status"] == status
                    and rows[candidate]["answer"]["route"]
                    == rows[parent]["answer"]["route"]
                    and cost(rows[candidate]["problem"]) < cost(rows[parent]["problem"])
                ):
                    chosen = candidate
                    reduced = True
            r = rows[chosen]
            ans = r["answer"]
            name = f"evidence-{j}-{status.lower()}"
            record = measure_input(config, r["problem"], ans["ids"], ans["mass"])
            proofs.append((name, record))
            witnesses.append(
                {
                    "index": chosen,
                    "first": first,
                    "reduced": reduced,
                    "cost": cost(r["problem"]),
                    "route": ans["route"],
                    "observed": ans["ids"],
                    "proof": f"{name}/Witness.lean",
                    **local[chosen],
                }
            )
        reports.append(
            {
                "kind": kind,
                "contract": config["algorithm"],
                "ideal": dict(Counter(g["status"] for g in alt)),
                "ideal_tv_ppm": max((g["tv_ppm"] for g in alt), default=None),
                "input": config.get("domain", {}).get(
                    "representation",
                    "logits"
                    if kind == "logit_cdf"
                    else "integer ratios"
                    if kind in ("counts", "gumbel")
                    else "probs",
                ),
                "device": device,
                "solver": job["solver"],
                "budget": config["budget"],
                "routes": dict(Counter(r["answer"]["route"] for r in rows)),
                "phase": dict(Counter(r["phase"] for r in rows)),
                "masks_only": sum(not r["answer"]["mass"] for r in rows)
                if kind in FILTERS
                else 0,
                "sizes": sorted({width(r["problem"]["weights"]) for r in rows}),
                "results": dict(categories),
                "primary": dict(primary),
                "measurements": len(rows),
                "max_grid": max(
                    (
                        g["gap"]
                        for g in local
                        if g["status"] in ("EXACT", "WITHIN", "OVER")
                    ),
                    default=None,
                ),
                "max_tv_ppm": max(g["tv_ppm"] for g in local)
                if kind in FILTERS or kind == "counts"
                else None,
                "witnesses": witnesses,
                "frequencies": samples,
                "unstable": unstable,
            }
        )
    if pos != len(grades):
        raise ValueError("extra judgments")
    code = 2 if findings else 3 if incomplete else 0
    return {"exit": code, "incomplete": incomplete, "groups": reports}, proofs


def markdown(report):
    title = {0: "已测输入在预算内", 2: "发现契约违例或统计超限", 3: "仍有未决结果"}
    lines = [
        "# 采样验证报告",
        "",
        f"**{title[report['exit']]}**",
        "",
        "主测试包括原始输入和自适应变异。复核列单列缩减与重复执行。同一缺陷可能产生多个观测，命中比例不能直接外推到业务流量。",
        "模型证书描述声明的算法。设备证书以记录的输入和输出为前提。未对二进制或所有未测输入做正确性证明。",
        "",
    ]
    for j, g in enumerate(report["groups"]):
        metrics = []
        if g["max_grid"] is not None:
            metrics.append(f"最大数值偏移为 {g['max_grid']} 格")
        if g["max_tv_ppm"] is not None:
            metrics.append(f"最大 TV 为 {g['max_tv_ppm']} ppm")
        budget = "，".join(f"{k} = {v}" for k, v in sorted(g["budget"].items()))
        lines.extend(
            [
                f"## {j} · {g['kind']} · {g['device']['device']}",
                "",
                f"适配器为 {g['device']['adapter']}，求解状态为 {g['solver']['status']}。共记录 {g['measurements']} 次观测。",
                f"输入为 {g['input']}。词表大小为 {', '.join(map(str, g['sizes']))}。预算为 {budget}。",
                "，".join(metrics) + "。" if metrics else "",
                "",
                "| 结果 | 主测试 | 复核 |",
                "|---|---:|---:|",
            ]
        )
        for s, n in sorted(g["results"].items()):
            m = g["primary"].get(s, 0)
            lines.append(f"| {s} | {m} | {n - m} |")
        lines += ["", "执行路径为 " + ", ".join(g["routes"]) + "。", ""]
        if g["ideal"]:
            actual, alt = (
                ("阈值处保留全部并列项", "最短前缀")
                if g["kind"] == "topp"
                else ("FP32 乘法", "精确乘法")
            )
            lines.append(
                f"判定采用{actual}。同一批输出按{alt}重算，含复核共 {sum(g['ideal'].values())} 项，其中 {g['ideal'].get('OVER', 0)} 项超过预算，最大 TV 为 {g['ideal_tv_ppm']} ppm。对照结果不计入本契约的失败数。"
            )
        if g["solver"].get("admitted") == 0:
            lines.append("模型解不符合物理输入域，本轮只用了黑盒生成。")
        if g["masks_only"]:
            lines.append(
                f"有 {g['masks_only']} 项仅返回掩码，TV 按原权重在保留集合上重新归一计算。"
            )
        if g["unstable"]:
            lines.append("固定输入重复执行不一致，检查随机源和实际派发。")
        for x in g["witnesses"]:
            label = "缩减后" if x["reduced"] else "观测"
            lines.extend(
                [
                    (
                        f"- [{x['status']} 的 Lean 证书]({x['proof']})。{label}编号 {x['index']}，"
                        f"参考 {x['expected']}，实测 {x['observed']}。"
                        + (f"偏移 {x['gap']} 格。" if x["status"] == "OVER" else "")
                        + (
                            f"TV {x['tv_ppm']} ppm。"
                            if g["kind"] in FILTERS and x["status"] == "OVER"
                            else ""
                        )
                    )
                ]
            )
        if g["frequencies"]:
            lines.extend(
                [
                    "频数检验以独立同分布为前提，并对预先计划的比较数做联合校正。区间单位为 ppm。",
                    "",
                    "| 编号 | 抽样次数 | 经验 TV | TV 置信区间 | 结论 |",
                    "|---|---:|---:|---|---|",
                ]
            )
            for s in g["frequencies"]:
                lines.append(
                    f"| {s['index']} | {s['samples']} | {s['tv_ppm']} | [{s['lower_ppm']}, {s['upper_ppm']}] | {s['status']} |"
                )
        lines.append("")
    return "\n".join(lines) + "\n"
