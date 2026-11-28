#!/usr/bin/env python3
"""把「原厂 config」与「GKI defconfig 编译输出」做差，生成 Kleaf 可用的 defconfig fragment。

输入:
  <baseline.config>  GKI defconfig 的实际产物（make gki_defconfig 后的 .config）
  <target.config>    原厂设备的 .config（device/stock.config）
  <out.fragment>     输出 fragment，仅包含差异行，格式 CONFIG_X=y / # CONFIG_X is not set
"""
import re
import sys

CONFIG_RE = re.compile(r"^(CONFIG_[A-Za-z0-9_]+)=(.*)$")
UNSET_RE = re.compile(r"^# (CONFIG_[A-Za-z0-9_]+) is not set$")


def parse(path):
    vals = {}
    for line in open(path, errors="replace"):
        line = line.strip()
        m = CONFIG_RE.match(line)
        if m:
            vals[m.group(1)] = m.group(2)
            continue
        m = UNSET_RE.match(line)
        if m:
            vals[m.group(1)] = None
    return vals


def main():
    baseline, target, out = sys.argv[1], sys.argv[2], sys.argv[3]
    base = parse(baseline)
    want = parse(target)

    lines = []
    for key, val in sorted(want.items()):
        if base.get(key, "<absent>") == val:
            continue
        if val is None:
            lines.append(f"# {key} is not set")
        else:
            lines.append(f"{key}={val}")

    with open(out, "w") as fh:
        fh.write("\n".join(lines) + "\n")

    print(f"基线 {len(base)} 项 / 目标 {len(want)} 项 / 差异 {len(lines)} 行")


if __name__ == "__main__":
    main()