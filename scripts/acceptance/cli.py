"""acc —— acceptance-board 命令行。只做参数解析与打印,逻辑在各模块。"""
import argparse, datetime, json, subprocess, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import board, extract, locate, render, schema, serve, state, sync

TEMPLATES = Path(__file__).resolve().parents[2] / "skills" / "acceptance-board" / "templates"
PUBLISH_HELP = """发布 / 更新验收台(由 Claude 用 Artifact 工具执行):
1. 先 `acc build`(或 `acc build --with-state`)得到 board.html。
2. 调用 Artifact publish:file_path=<acc_dir>/board.html,icon=checklist,
   capabilities={"db": {"rules": [
     {"path": "selftests", "read": "view", "write": "owner"},
     {"path": "audits",    "read": "view", "write": "owner"},
     {"path": "verdicts",  "read": "view", "write": "admin"},
     {"path": "signoffs",  "read": "view", "write": "admin"},
     {"path": "config",    "read": "view", "write": "admin"}]}, "user": {}}
   已有 board.json 时带 url=<artifact_url> 原地更新。
3. 把结果 URL 回填:acc publish --url <URL>
注意:Chrome 扩展点不进 claude.ai 的 artifact iframe,交互用本地 board.html(acc build --with-state)验证。"""

class CliError(Exception):
    """可预期的失败:main() 打印 `✗ <msg>` 并返回 1,绝不吐 traceback。"""

def _read_json(path):
    try: return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e: raise CliError(f"无法读取 {path}:{e}")

def _data(args, check=True):
    d = locate.acceptance_dir(args.dir); path = d / "items.json"
    try: data = schema.load_items(path)
    except (OSError, ValueError) as e: raise CliError(f"无法读取 {path}:{e}")
    if check:  # 手改过的 items.json 缺字段时,别让下游 KeyError
        errs = schema.validate(data, allow_vague=True)  # 只防结构错误;不可观测词只在 validate / build 拦
        if errs: raise CliError(f"items.json 校验不过({len(errs)} 个问题),先跑 acc validate:{errs[0]}")
    return d, data

NO_URL = "<先 acc publish --url>"

def _board_url(d):
    bj = Path(d) / "board.json"
    if not bj.exists(): return NO_URL
    try: bd = json.loads(bj.read_text(encoding="utf-8"))
    except (OSError, ValueError): bd = None
    url = bd.get("artifact_url") if isinstance(bd, dict) else None
    if not isinstance(url, str) or not url:
        print("△ board.json 不合法,忽略"); return NO_URL
    return url

def _state(d):
    try: return state.load_all(d)
    except (OSError, ValueError) as e: raise CliError(str(e))

def _write_json(path, obj):
    Path(path).write_text(json.dumps(obj, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")

def _git_short_head(cwd):
    try: return subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()
    except Exception: return ""

def cmd_init(args):
    d = locate.acceptance_dir(args.dir); d.mkdir(parents=True, exist_ok=True); (d / "state").mkdir(exist_ok=True)
    today = datetime.date.today().isoformat()
    def put(src, dst):
        if dst.exists() and not args.force: print(f"保留 {dst.name}"); return
        t = (TEMPLATES / src).read_text(encoding="utf-8").replace("{{PROJECT}}", args.project).replace("{{DATE}}", today)
        dst.write_text(t, encoding="utf-8"); print(f"写入 {dst.name}")
    put("01-开发规范.template.md", d / "01-开发规范.md"); put("02-head.template.md", d / "02-head.md"); put("items.example.json", d / "items.json")
    for c in state.COLLECTIONS:
        if not (d / "state" / f"{c}.json").exists(): state.save(d, c, {})
    if not (d / "state" / "outbox.json").exists(): state.save(d, "outbox", [])
    gi = d / "state" / ".gitignore"
    if not gi.exists(): gi.write_text("_push/\n_pull/\n_versions.json\n", encoding="utf-8")
    print(f"acceptance 目录就绪:{d}\n下一步:按 SKILL.md 从 PRD 推导条目写进 items.json,然后 acc build")
    return 0

def cmd_validate(args):
    _, data = _data(args, check=False); errs = schema.validate(data, allow_vague=args.allow_vague)
    for e in errs: print("✗", e)
    for w in schema.warnings(data, allow_vague=args.allow_vague): print("△", w)
    print(f"{'通过' if not errs else '失败'}:{len(data['items'])} 条,{len(errs)} 个问题"); return 1 if errs else 0

def cmd_build(args):
    d, data = _data(args, check=False); errs = schema.validate(data, allow_vague=args.allow_vague)
    if errs:
        for e in errs: print("✗", e)
        print(f"校验失败,{len(errs)} 个问题,未生成"); return 1
    for w in schema.warnings(data, allow_vague=args.allow_vague): print("△", w)
    st = _state(d) if args.with_state else None
    head = (d / "02-head.md").read_text(encoding="utf-8") if (d / "02-head.md").exists() else ""
    (d / "03-功能点与验收标准.md").write_text(render.render_03(data), encoding="utf-8")
    (d / "02-UI验收标准.md").write_text(render.render_02(data, head), encoding="utf-8")
    (d / "board.html").write_text(board.render_board(data, board.TEMPLATE_PATH.read_text(encoding="utf-8"), st), encoding="utf-8")
    print(f"已生成 02 / 03 / board.html({len(data['items'])} 条{',含本地状态' if st else ''})"); return 0

def cmd_publish(args):
    d = locate.acceptance_dir(args.dir)
    if args.url:
        d.mkdir(parents=True, exist_ok=True)
        _write_json(d / "board.json", {"artifact_url": args.url, "published_at": state.now(), "schema": 1})
        print(f"已记录验收台地址:{args.url}"); return 0
    url = _board_url(d)
    print(PUBLISH_HELP); print("当前验收台地址:", url if url != NO_URL else "(无,首次发布)"); return 0

def cmd_import_json(args):
    d = locate.acceptance_dir(args.dir)
    raw = _read_json(args.path)
    if not isinstance(raw, dict): raise CliError(f"无法读取 {args.path}:顶层必须是对象")
    if args.project: raw["project"] = args.project
    if any(getattr(args, k) for k in ("title_03", "verify_legend", "order_note", "json_name")):
        doc = raw.get("doc")
        if not isinstance(doc, dict): doc = raw["doc"] = {}
        for k in ("title_03", "verify_legend", "order_note", "json_name"):
            if getattr(args, k): doc[k] = getattr(args, k)
    try: data = schema.apply_defaults(raw)
    except (AttributeError, TypeError, KeyError, ValueError) as e: raise CliError(f"无法读取 {args.path}:结构不合法({e})")
    errs = schema.validate(data, allow_vague=args.allow_vague)
    for e in errs: print("✗", e)
    for w in schema.warnings(data, allow_vague=args.allow_vague): print("△", w)
    if errs: print(f"校验失败,{len(errs)} 个问题,未写入"); return 1
    d.mkdir(parents=True, exist_ok=True)
    _write_json(d / "items.json", data)
    print(f"已写入 {d / 'items.json'}({len(data['items'])} 条)"); return 0

def cmd_selftest(args):
    if args.ev_error: print("✗ --url/--path 必须跟在对应的 --evidence 之后(每条证据最多一个 --url、一个 --path)"); return 3
    d, data = _data(args)
    _state(d); state.outbox(d)  # 先确认状态文件完好,损坏走退出码 1 而不是被当作密钥拦截(3)
    ev = args.ev or []
    build = args.build or _git_short_head(d)
    try: doc = state.record_selftest(d, data, args.id, args.status, build, args.note or "", ev, by=args.by)
    except KeyError as e: print("✗", e.args[0]); return 2
    except ValueError as e: print("✗", e); return 3
    print(f"{args.id} ← {doc['status']} @ {doc['build'] or '(无 build)'},证据 {len(ev)} 条;待推送 {len(state.outbox(d))} 条(acc push)"); return 0

def cmd_status(args):
    d, data = _data(args); st = _state(d)
    if args.json:
        print(json.dumps({"counts": state.counts(data, st, args.milestone), "items": {i["id"]: state.status_of(i["id"], st) for i in data["items"] if not args.milestone or i["milestone"] == args.milestone}}, ensure_ascii=False, indent=1)); return 0
    c = state.counts(data, st, args.milestone)
    print(f"共 {c['total']} 条 · 开发自测 {c['dev_pass']} · 通过 {c['pass']} · 不通过 {c['fail'] + c['block']} · 证据不足 {c['weak']} · 进行中 {c['in_progress']} · 未开始 {c['none']}")
    for ms in data["milestones"]:
        if args.milestone and ms["id"] != args.milestone: continue
        mc = state.counts(data, st, ms["id"]); signed = st["signoffs"].get(ms["id"], {}).get("signed")
        print(f"\n{ms['id']} {ms['name']}  自测 {mc['dev_pass']}/{mc['total']} 通过 {mc['pass']} 不通过 {mc['fail'] + mc['block']} 证据不足 {mc['weak']}  {'已签字' if signed else '未签字'}")
        for i in data["items"]:
            if i["milestone"] == ms["id"]: print(f"  {i['id']:<8} {i['priority']} {state.status_of(i['id'], st):<6} {i['title']}")
    ob = state.outbox(d)
    if ob: print(f"\n待推送 {len(ob)} 条(acc push)")
    return 0

def cmd_failing(args):
    d, data = _data(args); rows = state.failing(data, _state(d))
    if args.json: print(json.dumps(rows, ensure_ascii=False, indent=1))
    else:
        for r in rows: print(f"{r['id']} [{r['status']}] {r['title']} —— {r['note'] or '(无备注)'}")
        print("没有不通过的条目" if not rows else f"{len(rows)} 条需要修复")
    return 1 if rows else 0

def cmd_gate(args):
    d, data = _data(args); gaps = state.gate(data, _state(d), args.milestone)
    for g in gaps: print("✗", g)
    print(f"{args.milestone}:{'可放行' if not gaps else f'{len(gaps)} 个缺口,不能开下一里程碑'}"); return 1 if gaps else 0

def cmd_push(args):
    d = locate.acceptance_dir(args.dir)
    if args.done:
        if args.version: sync.set_versions(d, args.version)
        sync.mark_pushed(d); print(f"outbox 已清空,记录 {len(args.version or [])} 个 version"); return 0
    writes = sync.push_manifest(d)
    for e in sync.skipped_entries(d):
        if sync.entry_problem(e) == "id": print(f"△ 跳过不合法 id:{e['doc_id']}(id 只能用 ASCII 字母数字 _ - . ~ : @ +,改 items.json 的 id 后重新 selftest)")
        else: print(f"△ 跳过不合法 outbox 项:{json.dumps(e, ensure_ascii=False)}")
    if not writes:
        n = len(state.outbox(d))
        print(f"△ outbox 有 {n} 条找不到对应文档,已忽略(acc push --done 可清空)" if n else "没有待推送的改动"); return 0
    url = _board_url(d)
    batches = sync.chunks(writes, 50)
    print(f"共 {len(writes)} 个 doc,{len(batches)} 批。每批用 ArtifactData action=batch, url={url}, writes=如下;全部成功后执行 acc push --done --version <集合>/<id>=<N>…(N 取 batch 结果里每个 doc 的 version)")
    for k, b in enumerate(batches, 1): print(f"=== batch {k}/{len(batches)} ==="); print(json.dumps(b, ensure_ascii=False, indent=1))
    unknown = sync.unknown_version_keys(d, writes)
    if unknown:
        print(f"△ 以下 doc 线上已存在但本地不知道 version,直接推会被拒:{', '.join(unknown)}")
        print("  先对每个 doc 执行 ArtifactData action=get(结果带 version),再 acc versions <集合>/<id>=<N>,然后重新 acc push")
    print("提示:首次发布后第一次推送前先对五个集合 ArtifactData list + acc pull;推送被拒(version_mismatch:缺 if_version 或版本过期,错误里给出当前 version)→ acc versions <集合>/<id>=<N> 记下后重新 acc push。ArtifactData 落盘的拉取文件不带 version,version 只能从 get / list / batch 的结果里抄")
    return 0

def cmd_versions(args):
    d = locate.acceptance_dir(args.dir)
    if args.pairs:
        try: new = sync.set_versions(d, args.pairs)
        except ValueError as e: raise CliError(str(e))
        print(f"已记录 {len(new)} 个 version"); return 0
    vers = sync.versions(d)
    if not vers: print("没有已知 version(首次推送后用 acc push --done --version … 记录)"); return 0
    for k in sorted(vers): print(f"{k}\t{'未知(线上已存在)' if vers[k] == sync.UNKNOWN else vers[k]}")
    return 0

def cmd_pull(args):
    d = locate.acceptance_dir(args.dir); rep = sync.absorb_pull(d, d / "state" / "_pull")
    skipped = rep.pop("_skipped", [])
    if not rep and not skipped:
        print(f"state/_pull 为空。先对五个集合各执行 ArtifactData action=list, collection=<名>, query={{\"limit\":1000}}, out_dir={d / 'state' / '_pull'};结果带 next_cursor 时用 query.cursor 继续直到为空;再 acc pull"); return 0
    for c, r in rep.items(): print(f"{c}: 更新 {r['updated']},保留本地 {r['kept']}")
    for s in skipped: print(f"△ 跳过 {s}")
    return 0

def cmd_serve(args):
    d, _ = _data(args); _state(d)  # 先把 items.json / state 的结构错误挡在启动前
    try: srv = serve.make_server(d, port=args.port, by=args.by)
    except OSError as e: raise CliError(f"端口 {args.port} 起不来:{e}(换 --port,或已有 acc serve 在跑)")
    url = f"http://127.0.0.1:{srv.server_address[1]}/"
    print(f"本地验收台:{url}\n判定 / 签字 / 配置勾选直接写进 {d / 'state'}(by={args.by}),并进 outbox 待 acc push。Ctrl-C 停止。")
    if args.open:
        import webbrowser; webbrowser.open(url)
    if args.check: srv.server_close(); return 0  # 只验证能起来(测试用)
    try: srv.serve_forever()
    except KeyboardInterrupt: print("\n已停止")
    finally: srv.server_close()
    return 0

def cmd_extract(args):
    d, data = _data(args, check=False)
    lp = Path(args.ledger) if args.ledger else extract.ledger_path_for(locate.git_root(d) or d.parent.parent)
    if not lp.exists(): print(f"没有 Foreman 清单:{lp}"); return 0
    ledger = _read_json(lp)
    if not isinstance(ledger, dict): raise CliError(f"无法读取 {lp}:顶层必须是对象")
    if not isinstance(ledger.get("items", []), list): raise CliError("Foreman 清单格式不对:items 必须是列表")
    if not isinstance(data.get("drafts", []), list): raise CliError(f"无法读取 {d / 'items.json'}:drafts 必须是数组")
    n = extract.merge_drafts(data, extract.drafts_from_ledger(ledger))
    _write_json(d / "items.json", data)
    print(f"新增草稿 {n} 条到 items.json 的 drafts 段;补齐 steps / expect / verify 后挪进 items"); return 0

class _Evidence(argparse.Action):
    """每个 --evidence 新开一条证据,存在 namespace.ev(按命令行顺序)。"""
    def __call__(self, parser, ns, values, option_string=None):
        if ns.ev is None: ns.ev = []
        ns.ev.append({"text": values})

class _Attach(argparse.Action):
    """--url / --path 挂到最近一次 --evidence;前面没有证据、或同一条重复给,置 ev_error。"""
    def __call__(self, parser, ns, values, option_string=None):
        key = self.option_strings[0].lstrip("-")
        if not ns.ev or key in ns.ev[-1]: ns.ev_error = True
        else: ns.ev[-1][key] = values

def build_parser():
    p = argparse.ArgumentParser(prog="acc", description="验收台:条目生成、自测回写、同步与闸门")
    p.add_argument("--dir", help="acceptance 目录(默认 <git 根>/docs/acceptance,或 ACC_DIR)")
    s = p.add_subparsers(dest="cmd", required=True)
    a = s.add_parser("init", help="铺目录与模板"); a.add_argument("--project", required=True); a.add_argument("--force", action="store_true"); a.set_defaults(fn=cmd_init)
    a = s.add_parser("validate", help="校验 items.json"); a.add_argument("--allow-vague", action="store_true"); a.set_defaults(fn=cmd_validate)
    a = s.add_parser("build", help="生成 02 / 03 / board.html"); a.add_argument("--with-state", action="store_true"); a.add_argument("--allow-vague", action="store_true"); a.set_defaults(fn=cmd_build)
    a = s.add_parser("publish", help="发布说明 / 回填 Artifact 地址"); a.add_argument("--url"); a.set_defaults(fn=cmd_publish)
    a = s.add_parser("import-json", help="导入旧版 acceptance-items.json"); a.add_argument("path"); a.add_argument("--project")
    for k in ("title-03", "verify-legend", "order-note", "json-name"): a.add_argument(f"--{k}", dest=k.replace("-", "_"))
    a.add_argument("--allow-vague", action="store_true"); a.set_defaults(fn=cmd_import_json)
    a = s.add_parser("selftest", help="写开发自测"); a.add_argument("id"); a.add_argument("--status", required=True, choices=state.SELFTEST_STATUSES)
    a.add_argument("--build"); a.add_argument("--note"); a.add_argument("--evidence", action=_Evidence); a.add_argument("--url", action=_Attach); a.add_argument("--path", action=_Attach)
    a.add_argument("--by", default="dev"); a.set_defaults(fn=cmd_selftest, ev=None, ev_error=False)
    a = s.add_parser("status", help="四列进度"); a.add_argument("--milestone"); a.add_argument("--json", action="store_true"); a.set_defaults(fn=cmd_status)
    a = s.add_parser("failing", help="不通过 / 阻塞的条目"); a.add_argument("--json", action="store_true"); a.set_defaults(fn=cmd_failing)
    a = s.add_parser("gate", help="里程碑闸门检查"); a.add_argument("milestone"); a.set_defaults(fn=cmd_gate)
    a = s.add_parser("push", help="生成推送清单 / 标记已推送"); a.add_argument("--done", action="store_true")
    a.add_argument("--version", action="append", metavar="集合/id=N", help="与 --done 连用:记录 batch 结果里的 version(可重复)"); a.set_defaults(fn=cmd_push)
    s.add_parser("pull", help="吸收拉取结果").set_defaults(fn=cmd_pull)
    a = s.add_parser("versions", help="查看 / 记录线上 doc 的 version(推送 if_version 用)"); a.add_argument("pairs", nargs="*", metavar="集合/id=N"); a.set_defaults(fn=cmd_versions)
    a = s.add_parser("serve", help="本地验收台:起 127.0.0.1 服务,页面上判定 / 签字直接写进 state/")
    a.add_argument("--port", type=int, default=8765); a.add_argument("--by", default="local", help="写进判定的 by 字段(默认 local)")
    a.add_argument("--open", action="store_true", help="起来后用默认浏览器打开"); a.add_argument("--check", action="store_true", help=argparse.SUPPRESS); a.set_defaults(fn=cmd_serve)
    a = s.add_parser("extract", help="从 Foreman 清单导出草稿"); a.add_argument("--ledger"); a.set_defaults(fn=cmd_extract)
    return p

def main(argv=None):
    args = build_parser().parse_args(argv)
    try: return args.fn(args)
    except CliError as e: print(f"✗ {e}"); return 1
    except (OSError, ValueError) as e: print(f"✗ {e}"); return 1  # 兜底:状态文件损坏 / 写入失败等,不吐 traceback
    except (KeyError, TypeError, AttributeError) as e:
        print(f"✗ 内部错误:{type(e).__name__}: {e}(items.json 或 state 可能不合法,先跑 acc validate)"); return 1

if __name__ == "__main__": sys.exit(main())
