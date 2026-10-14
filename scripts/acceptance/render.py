"""把 items.json 渲染成 03-功能点与验收标准.md 和 02-UI验收标准.md 的逐页部分。
格式刻意与 artux gen_items.py 逐字节一致(第一个真实用例要能对照)。"""

def _p(items, pri): return sum(i["priority"] == pri for i in items)

def render_03(data: dict) -> str:
    items, doc = data["items"], data["doc"]
    L = [f'# {doc["title_03"]}', '',
         '| 项 | 值 |', '|---|---|', f'| 版本 | v{data["version"]}({data["generated_at"]}) |',
         f'| 条目数 | {len(items)}(P0 {_p(items,"P0")} / P1 {_p(items,"P1")} / P2 {_p(items,"P2")}) |',
         f'| 机器可读版 | `{doc.get("json_name", "items.json")}`(验收台读同一份) |',
         '| 判定方式 | 在线验收台逐条判定:通过 / 不通过 / 阻塞 + 备注;里程碑签字 |', '',
         '**优先级**:P0 = 里程碑签字前必须通过;P1 = 应通过,不通过需写明理由与补做时间;P2 = 可延后到下一里程碑。',
         doc["verify_legend"], '',
         '## 里程碑总览', '', '| 里程碑 | 名称 | 条目数 | P0 |', '|---|---|---|---|']
    for ms in data["milestones"]:
        its = [i for i in items if i["milestone"] == ms["id"]]
        L.append(f'| {ms["id"]} | {ms["name"]} | {len(its)} | {_p(its,"P0")} |')
    L += ['', doc["order_note"], '']
    for m in data["modules"]:
        its = [i for i in items if i["module"] == m["id"]]
        L += [f'## {m["id"]} {m["name"]}', '', m.get("desc", ""), '']
        for i in its:
            head = f'`{i["milestone"]}` · `{i["priority"]}` · {" / ".join(i["verify"])} · 依据:{i["prd"]}'
            if i.get("page"): head += f' · 页面 {i["page"]}'
            L += [f'### {i["id"]} {i["title"]}', '', head, '', i["desc"], '',
                  f'- **前置**:{i["pre"]}', '- **步骤**:']
            L += [f'  {n}. {s}' for n, s in enumerate(i["steps"], 1)]
            L += ['- **预期**:'] + [f'  - {e}' for e in i["expect"]] + ['']
    L += ['## 配置待办(需维护者提供)', '', '| 编号 | 需要时点 | 事项 | 说明 |', '|---|---|---|---|']
    for c in data["config"]:
        L.append(f'| {c["id"]} | {c["milestone"]} | {c["title"]} | {c["desc"]} |')
    return '\n'.join(L) + '\n'

def render_02(data: dict, head: str) -> str:
    ui = data["doc"].get("ui_module", "U")
    items = data["items"]
    P = []
    for i in [x for x in items if x["module"] == ui and x.get("page")]:
        title = i["title"].split(" ", 1)[1] if " " in i["title"] else i["title"]
        P += [f'### {i["page"]} {title}(`{i["id"]}`,{i["milestone"]})', '',
              f'**内容**:{i["desc"]}', '', '**页面专项标准**:']
        P += [f'- {e}' for e in i["expect"] if not e.startswith('满足通用标准')]
        rel = [x["id"] for x in items if x.get("page") == i["page"] and x["module"] != ui]
        if rel: P += ['', f'**关联功能条目**:{"、".join(rel)}']
        P += ['']
    return head + '\n'.join(P)
