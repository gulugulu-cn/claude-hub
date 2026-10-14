"""acc —— acceptance-board 命令行。只做参数解析与打印,逻辑在各模块。"""
import argparse, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import locate, schema

def cmd_validate(args):
    d = locate.acceptance_dir(args.dir)
    path = d / "items.json"
    try:
        data = schema.load_items(path)
    except (OSError, ValueError) as e:
        print(f"✗ 无法读取 {path}:{e}")
        return 1
    errs = schema.validate(data)
    for e in errs: print("✗", e)
    for w in schema.warnings(data): print("△", w)
    print(f"{'通过' if not errs else '失败'}:{len(data['items'])} 条,{len(errs)} 个问题")
    return 1 if errs else 0

def build_parser():
    p = argparse.ArgumentParser(prog="acc", description="验收台:条目生成、自测回写、同步与闸门")
    p.add_argument("--dir", help="acceptance 目录(默认 <git 根>/docs/acceptance,或 ACC_DIR)")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("validate", help="校验 items.json").set_defaults(fn=cmd_validate)
    return p

def main(argv=None):
    args = build_parser().parse_args(argv)
    return args.fn(args)

if __name__ == "__main__":
    sys.exit(main())
