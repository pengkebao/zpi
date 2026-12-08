#!/usr/bin/env python3
"""修复 zpi 旧版 writeMessageJson 图片块尾逗号 bug 产生的损坏会话文件。

用法: python3 fix-session-json.py <session.jsonl> [<更多.jsonl>...]

损坏模式: "},]" (content 数组里 text 块后的 image 块被旧代码跳过但逗号已写)。
修复: "},]" → "\"}]"。修复前自动备份为 <file>.bak-<时间戳>。
已修复/干净的行不动。
"""
import sys, json, time

def fix_file(path: str) -> None:
    with open(path, encoding='utf-8') as f:
        lines = f.readlines()
    bak = f"{path}.bak-{time.strftime('%H%M%S')}"
    out, report = [], []
    for n, l in enumerate(lines):
        if not l.strip():
            out.append(l); continue
        try:
            json.loads(l); out.append(l); continue
        except json.JSONDecodeError:
            pass
        raw = l.rstrip('\n')
        repaired = raw.replace('"},]', '"}]')
        try:
            json.loads(repaired)
            out.append(repaired + '\n')
            report.append(f"  line {n+1}: repaired")
        except json.JSONDecodeError as e:
            out.append(l)
            report.append(f"  line {n+1}: STILL BROKEN ({e}) — 未动，请人工检查")
    with open(bak, 'w', encoding='utf-8') as f:
        f.writelines(lines)
    with open(path, 'w', encoding='utf-8') as f:
        f.writelines(out)
    print(f"{path}")
    for r in report:
        print(r)
    if not report:
        print("  (clean — nothing to fix)")
    print(f"  backup: {bak}")

if __name__ == '__main__':
    for p in sys.argv[1:]:
        fix_file(p)
