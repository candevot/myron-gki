#!/usr/bin/env python3
"""对编出来的 vmlinux 做 KMI 校验：符号名 + CRC 逐条比对原厂契约。

输入:
  <vmlinux>            编出来的内核 vmlinux（ELF64 LE，GKI Kleaf 产物的 vmlinux）
  <contract.json>      tools/elfsym.py 生成的契约（required_symbols + expected_crc）
  [--core-required F]  只校验该文件里列出的符号（core 必须提供的那批），默认全部校验

取数方式（CONFIG_HAVE_ARCH_PREL32_RELOCATIONS=y）:
  __ksymtab*         struct kernel_symbol { s32 value_off; s32 name_off; s32 ns_off; }
  __ksymtab_strings  名字字符串池
  __kcrctab*         u32 CRC，与同名 eb 段条目顺序一一对应
退出码: 0 通过 / 1 不通过
"""
import json
import struct
import sys

KSYM_ENTRY = 12
SH_TYPE, SH_ADDR, SH_OFFSET, SH_SIZE = 1, 3, 4, 5


def load_elf(path):
    data = open(path, "rb").read()
    if data[:4] != b"\x7fELF":
        raise SystemExit(f"{path} 不是 ELF")
    if data[4] != 2 or data[5] != 1:
        raise SystemExit("只支持 ELF64 小端")
    (e_shoff,) = struct.unpack_from("<Q", data, 0x28)
    (e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from("<HHH", data, 0x3A)
    secs = [struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize)
            for i in range(e_shnum)]
    v = secs[e_shstrndx]
    shstr = data[v[SH_OFFSET]:v[SH_OFFSET] + v[SH_SIZE]]
    names = []
    for v in secs:
        n = v[0]
        names.append(shstr[n:shstr.find(b"\0", n)].decode("utf-8", "replace"))
    return data, secs, names


def build_exports(data, secs, names):
    """返回 {符号名: crc}。"""
    info = {}
    for idx, nm in enumerate(names):
        v = secs[idx]
        info[nm] = v

    strtab_sec = info.get("__ksymtab_strings")
    if strtab_sec is None:
        return {}

    # 收集成对的 (ksymtab 段, kcrctab 段)
    pairs = []
    for nm in names:
        if nm.startswith("__ksymtab"):
            ctab = nm.replace("__ksymtab", "__kcrctab", 1)
            if ctab in info:
                pairs.append((nm, ctab))

    exports = {}
    for ktab, ctab in pairs:
        kv = info[ktab]
        cv = info[ctab]
        count = kv[SH_SIZE] // KSYM_ENTRY
        ncrc = cv[SH_SIZE] // 4
        if count != ncrc:
            print(f"[warn] {ktab}: {count} 条目 / {ctab}: {ncrc} CRC，取较小值")
        for i in range(min(count, ncrc)):
            base = kv[SH_OFFSET] + i * KSYM_ENTRY
            _value_off, name_off, _ns_off = struct.unpack_from("<iii", data, base)
            str_vaddr = kv[SH_ADDR] + i * KSYM_ENTRY + 4 + name_off
            if not (strtab_sec[SH_ADDR] <= str_vaddr < strtab_sec[SH_ADDR] + strtab_sec[SH_SIZE]):
                continue
            p = strtab_sec[SH_OFFSET] + (str_vaddr - strtab_sec[SH_ADDR])
            sym = data[p:data.find(b"\0", p)].decode("utf-8", "replace")
            if not sym:
                continue
            (crc,) = struct.unpack_from("<I", data, cv[SH_OFFSET] + i * 4)
            exports[sym] = crc
    return exports


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) < 2:
        print(__doc__)
        return 2
    vmlinux, contract_path = args[0], args[1]

    core_file = None
    if "--core-required" in sys.argv:
        core_file = sys.argv[sys.argv.index("--core-required") + 1]

    contract = json.load(open(contract_path))
    expected = contract["expected_crc"]
    if core_file:
        core = set(json.load(open(core_file))["core_required"])
        expected = {k: v for k, v in expected.items() if k in core}
    print(f"契约条目: {len(expected)}")

    data, secs, names = load_elf(vmlinux)
    exports = build_exports(data, secs, names)
    print(f"vmlinux 导出: {len(exports)}")
    # 解析自检：布局变更时宁可报「解析异常」，也不能误判成「KMI 不符」
    if len(exports) < 1000:
        print("解析自检失败：导出符号数偏少，__ksymtab/__kcrctab 布局可能已变更")
        return 1
    uniq_crc = len({c for c in exports.values()})
    if uniq_crc < len(exports) // 10:
        print(f"解析自检失败：CRC 去重后仅 {uniq_crc} 个（共 {len(exports)}），"
              "说明 CRC 段错位，校验结果不可信")
        return 1
    # 抽样核对：契约里的符号应大量命中 vmlinux 导出
    hit = sum(1 for s in expected if s in exports)
    ratio = hit / max(1, len(expected))
    print(f"契约命中率: {hit}/{len(expected)} = {ratio:.1%}")
    if ratio < 0.30:
        print("解析自检失败：命中率过低，通常是取错了符号表或源码版本偏差过大")
        return 1

    missing = [s for s in expected if s not in exports]
    crc_bad = [(s, expected[s], exports[s]) for s in expected
               if s in exports and exports[s] != expected[s]]

    print(f"缺失 {len(missing)} 条，CRC 不符 {len(crc_bad)} 条")
    for s in missing[:15]:
        print("  MISS", s)
    for s, want, got in crc_bad[:15]:
        print(f"  CRC  {s}: 期望 {want:#010x} 实际 {got:#010x}")

    if missing or crc_bad:
        print("\n结论：KMI 不符，刷入会掉特性，拒绝出包。")
        return 1
    print("\n结论：KMI 全部匹配。")
    return 0


if __name__ == "__main__":
    sys.exit(main())