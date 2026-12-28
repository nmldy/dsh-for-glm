#!/usr/bin/env bash
# dsh-glm-provider 安装器:把 zhipu 按量计费 provider 路由合并进 DSH settings。
# (加固版: 配置写回改为同目录临时文件 + fsync + os.replace 原子替换，并保留原文件权限)
#
# 用法:
#   bash install.sh            # 检查模式:报告当前状态 + 打印手动合并指引
#   bash install.sh --apply    # 备份 ~/.dsh/settings.yaml 后幂等合并(需 python3 + PyYAML)
#   bash install.sh --apply --force   # 已存在 zhipu 路由时强制覆盖为本仓库版本
#
# 环境变量:DSH_SETTINGS(默认 ~/.dsh/settings.yaml)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH="$SCRIPT_DIR/settings-patch.yaml"
HOMEDIR="$(getent passwd "$(id -u)" | cut -d: -f6)"
SETTINGS="${DSH_SETTINGS:-$HOMEDIR/.dsh/settings.yaml}"
APPLY=0; FORCE=0
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    --force) FORCE=1 ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

[ -f "$PATCH" ] || { echo "error: 找不到 $PATCH" >&2; exit 1; }

echo "settings : $SETTINGS"
if [ ! -f "$SETTINGS" ]; then
  echo "error: 未找到 DSH settings($SETTINGS)。先用 DSH 启动一次以生成骨架,或用 DSH_SETTINGS 指定。" >&2
  exit 1
fi

python3 - "$SETTINGS" "$PATCH" $APPLY $FORCE <<'PYEOF'
import os, sys, shutil, stat, tempfile, datetime

settings_path, patch_path = sys.argv[1], sys.argv[2]
args = sys.argv[3:]
apply_mode, force = ("1" in args), ("--force" in args)

try:
    import yaml
except ImportError:
    print("error: 需要 PyYAML(pip install pyyaml 或使用发行版包)。检查模式仍可查看 settings-patch.yaml。")
    sys.exit(3)

with open(settings_path, encoding="utf-8") as f:
    settings = yaml.safe_load(f) or {}
with open(patch_path, encoding="utf-8") as f:
    patch = yaml.safe_load(f) or {}
patch_provider = patch.get("llm-pi-ai", {}).get("providers", {}).get("zhipu")
if not patch_provider:
    print("error: settings-patch.yaml 里没有 zhipu 路由,仓库内容损坏?")
    sys.exit(1)

providers = settings.setdefault("llm-pi-ai", {}).setdefault("providers", {})
existing = providers.get("zhipu")

if existing is not None and not force:
    models = existing.get("models") or []
    print(f"zhipu 路由已存在({len(models)} 个模型)。如需覆盖为本仓库版本,加 --force。")
    sys.exit(0)

if apply_mode:
    backup = settings_path + ".bak-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    shutil.copy2(settings_path, backup)
    print("备份:", backup)
    providers["zhipu"] = patch_provider
    # 同目录临时文件 + fsync + 原子替换，避免写入中断导致 settings.yaml 损坏
    orig_mode = stat.S_IMODE(os.stat(settings_path).st_mode)
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=os.path.dirname(os.path.abspath(settings_path)),
            prefix=".settings.yaml.tmp-", delete=False
        ) as tmp:
            tmp_path = tmp.name
            yaml.safe_dump(settings, tmp, allow_unicode=True, sort_keys=False, default_flow_style=False)
            tmp.flush()
            os.fsync(tmp.fileno())
        with open(tmp_path, encoding="utf-8") as f:
            yaml.safe_load(f)  # 写后校验
        os.chmod(tmp_path, orig_mode)
        os.replace(tmp_path, settings_path)
        tmp_path = None
    finally:
        if tmp_path is not None and os.path.exists(tmp_path):
            os.unlink(tmp_path)
    print(f"已合并 zhipu 路由({len(patch_provider.get('models', []))} 个模型)并写回。")
    print("注意:重写会丢失原文件注释;备份已保留。重启 DSH 后生效。")
else:
    print("检查模式:未做任何修改。手动合并 = 把 settings-patch.yaml 中 providers: 之下的")
    print("zhipu: 整块复制进 settings.yaml 的 llm-pi-ai.providers: 之下;或加 --apply 自动合并。")
PYEOF
