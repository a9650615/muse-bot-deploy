#!/usr/bin/env python3
"""以逐行方式編輯 OpenMausBot team.yaml（只用 stdlib，不改動其他行）。

模式：
  edit    確保 bot 區塊存在（不存在才新增），並確保 bot 在指定房間的成員名單內。
  remove  移除 bot 區塊，並從所有房間名單移除。

team.yaml 結構假設（與 openmausbot team apply 接受的格式一致）：
  bots:
    - name: <bot>
      title: ...
      soul: |-
        ...
  rooms:
    - name: <room>
      members: [A, B]      # 或 block 形式：
      # members:
      #   - A

用法（edit）：
  team_edit.py --file F --bot-name NAME --rooms "RoomA,RoomB" \
      --model MODEL --effort low --approval ask --computer off \
      --soul-file FILE [--title T] [--description D] [--check]
用法（remove）：
  team_edit.py --file F --bot-name NAME --remove [--check]

--check 只報告不寫檔：無需變更回傳 0，需要變更回傳 3，錯誤回傳 1。
一般模式有變更才寫檔，並印出 CHANGED/UNCHANGED 行（不印任何值內容以外的秘密；
team.yaml 本身不含 token，但仍只印摘要）。
"""
import argparse
import re
import sys


def fail(msg):
    print(f"team_edit: ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def section_bounds(lines, key):
    """回傳 (start, end) 索引：start 為 `key:` 行，end 為下一頂層鍵或檔尾。"""
    start = None
    for i, line in enumerate(lines):
        if re.match(rf"^{re.escape(key)}:\s*(#.*)?$", line):
            start = i
            break
    if start is None:
        return None
    end = len(lines)
    for j in range(start + 1, len(lines)):
        if lines[j].strip() and not lines[j][0].isspace():
            end = j
            break
    return start, end


def items_in_section(lines, start, end):
    """列出 section 內每個清單項目：(項目起始行, dash 縮排, name 值或 None)。

    只認第一個項目的 dash 縮排為「項目層級」；更深縮排的 `- xxx` 行
    （如房間 block 形式的 members 成員）不算項目，避免誤判邊界。
    """
    items = []
    item_dash = None
    for i in range(start + 1, end):
        m = re.match(r"^(\s*)- (.*)$", lines[i])
        if not m:
            continue
        if item_dash is None:
            item_dash = m.group(1)
        elif m.group(1) != item_dash:
            continue
        name = None
        nm = re.match(r"name:\s*(.+?)\s*$", m.group(2))
        if nm:
            name = nm.group(1).strip().strip('"').strip("'")
        items.append((i, m.group(1), name))
    return items


def yaml_dq(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def ensure_bot(lines, bot, meta):
    bounds = section_bounds(lines, "bots")
    if bounds is None:
        fail("team file has no top-level 'bots:' section")
    start, end = bounds
    items = items_in_section(lines, start, end)
    for _idx, _dash, name in items:
        if name == bot:
            return lines, False
    if items:
        dash = items[0][1]
    else:
        dash = "  "
    key_indent = dash + "  "
    soul_lines = meta["soul"].replace("{bot_name}", bot).splitlines()
    block = [
        f"{dash}- name: {bot}",
        f"{key_indent}title: {yaml_dq(meta['title'])}",
        f"{key_indent}description: {yaml_dq(meta['description'])}",
        f"{key_indent}soul: |-",
    ]
    for s in soul_lines:
        block.append(f"{key_indent}  {s.rstrip()}" if s.strip() else "")
    block += [
        f"{key_indent}model: {meta['model']}",
        f"{key_indent}effort: {meta['effort']}",
        f"{key_indent}approval: {meta['approval']}",
        f"{key_indent}computer: {meta['computer']}",
    ]
    insert_at = end
    while insert_at > start + 1 and not lines[insert_at - 1].strip():
        insert_at -= 1
    new_lines = lines[:insert_at] + block + lines[insert_at:]
    return new_lines, True


def remove_bot_block(lines, bot):
    bounds = section_bounds(lines, "bots")
    if bounds is None:
        fail("team file has no top-level 'bots:' section")
    start, end = bounds
    items = items_in_section(lines, start, end)
    for pos, (idx, _dash, name) in enumerate(items):
        if name == bot:
            nxt = items[pos + 1][0] if pos + 1 < len(items) else end
            return lines[:idx] + lines[nxt:], True
    return lines, False


def parse_flow_members(inner):
    parts = [p.strip() for p in inner.split(",")]
    return [p.strip('"').strip("'") for p in parts if p.strip()]


def ensure_room_member(lines, bot, room):
    bounds = section_bounds(lines, "rooms")
    if bounds is None:
        fail("team file has no top-level 'rooms:' section")
    start, end = bounds
    items = items_in_section(lines, start, end)
    available = [name for _i, _d, name in items if name]
    target = None
    for pos, (idx, _dash, name) in enumerate(items):
        if name == room:
            nxt = items[pos + 1][0] if pos + 1 < len(items) else end
            target = (idx, nxt)
            break
    if target is None:
        fail(f"room '{room}' not found in team file (available: {', '.join(available) or 'none'})")
    first, nxt = target
    for i in range(first, nxt):
        m = re.match(r"^(\s*members:\s*)\[(.*)\](.*)$", lines[i])
        if m:
            members = parse_flow_members(m.group(2))
            if bot in members:
                return lines, False
            members.append(bot)
            new_line = f"{m.group(1)}[{', '.join(members)}]{m.group(3)}"
            return lines[:i] + [new_line] + lines[i + 1:], True
        m2 = re.match(r"^(\s*members:\s*)(#.*)?$", lines[i])
        if m2:
            # block 形式：在既有成員行之後插入；找不到成員行則緊跟 members 行。
            last = i
            dash_indent = None
            for j in range(i + 1, nxt):
                mm = re.match(r"^(\s*)- (\S.*)$", lines[j])
                if mm:
                    dash_indent = mm.group(1)
                    last = j
                    if mm.group(2).strip().strip('"').strip("'") == bot:
                        return lines, False
                elif lines[j].strip() == "":
                    continue
                else:
                    break
            if dash_indent is None:
                dash_indent = m2.group(1).replace("members:", "  ").rstrip() + "  "
                dash_indent = "      "
            new_lines = lines[: last + 1] + [f"{dash_indent}- {bot}"] + lines[last + 1:]
            return new_lines, True
    fail(f"room '{room}' has no members list in team file")


def remove_room_member(lines, bot):
    bounds = section_bounds(lines, "rooms")
    if bounds is None:
        return lines, False
    start, end = bounds
    changed = False
    out = []
    in_members_block = False
    for i, line in enumerate(lines):
        if start <= i < end:
            m = re.match(r"^(\s*members:\s*)\[(.*)\](.*)$", line)
            if m:
                members = parse_flow_members(m.group(2))
                if bot in members:
                    members = [x for x in members if x != bot]
                    out.append(f"{m.group(1)}[{', '.join(members)}]{m.group(3)}")
                    changed = True
                    continue
            mb = re.match(r"^(\s*)members:\s*(#.*)?$", line)
            if mb:
                in_members_block = True
                out.append(line)
                continue
            if in_members_block:
                mm = re.match(r"^\s*- (\S.*)$", line)
                if mm and mm.group(1).strip().strip('"').strip("'") == bot:
                    changed = True
                    continue
                if line.strip() and not re.match(r"^\s*- ", line):
                    in_members_block = False
        out.append(line)
    return out, changed


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", required=True)
    ap.add_argument("--bot-name", required=True)
    ap.add_argument("--rooms", default="")
    ap.add_argument("--model", default="")
    ap.add_argument("--effort", default="low")
    ap.add_argument("--approval", default="ask")
    ap.add_argument("--computer", default="off")
    ap.add_argument("--title", default="")
    ap.add_argument("--description", default="")
    ap.add_argument("--soul-file", default="")
    ap.add_argument("--remove", action="store_true")
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()

    try:
        with open(args.file, "r", encoding="utf-8") as fh:
            original = fh.read()
    except OSError as exc:
        fail(f"cannot read team file: {exc.strerror or exc}")
    had_trailing_newline = original.endswith("\n")
    lines = original.splitlines()

    notes = []
    if args.remove:
        lines, changed = remove_bot_block(lines, args.bot_name)
        notes.append(("bot block removed" if changed else "bot block absent", changed))
        lines, changed2 = remove_room_member(lines, args.bot_name)
        notes.append(("room membership removed" if changed2 else "room membership already absent", changed2))
    else:
        if not args.model:
            fail("--model is required in edit mode (set MAUS_BOT_MODEL in config)")
        soul = ""
        if args.soul_file:
            try:
                with open(args.soul_file, "r", encoding="utf-8") as fh:
                    soul = fh.read()
            except OSError as exc:
                fail(f"cannot read soul file: {exc.strerror or exc}")
        meta = {
            "model": args.model,
            "effort": args.effort,
            "approval": args.approval,
            "computer": args.computer,
            "title": args.title or f"{args.bot_name} bot",
            "description": args.description or "外部節點信箱 bot：只在加入的房間聊天回覆，不執行指令、不讀寫檔案。",
            "soul": soul,
        }
        lines, changed = ensure_bot(lines, args.bot_name, meta)
        notes.append(("bot block added" if changed else "bot block already present", changed))
        rooms = [r.strip() for r in args.rooms.split(",") if r.strip()]
        for room in rooms:
            lines, changed = ensure_room_member(lines, args.bot_name, room)
            notes.append((f"room '{room}' membership added" if changed else f"room '{room}' membership already present", changed))

    any_change = any(c for _n, c in notes)
    for note, _c in notes:
        print(f"{'WOULD-CHANGE' if (args.check and any_change) else ('CHANGED' if _c else 'UNCHANGED')}: {note}")

    if args.check:
        sys.exit(3 if any_change else 0)
    if any_change:
        text = "\n".join(lines)
        if had_trailing_newline:
            text += "\n"
        try:
            with open(args.file, "w", encoding="utf-8") as fh:
                fh.write(text)
        except OSError as exc:
            fail(f"cannot write team file: {exc.strerror or exc}")
    sys.exit(0)


if __name__ == "__main__":
    main()
