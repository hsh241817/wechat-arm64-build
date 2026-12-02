#!/usr/bin/env bash
#
# 微信开发者工具 Linux ARM64 —— 跟随上游最新源码构建并打成一包
#
# 用途：在一台「能上网的 aarch64/ARM64 Linux」上运行（物理机、云 ARM 实例都行），
#       跑完生成一个 tar.gz，scp 到内网机器解压即可用，内网机器不需要联网、不需要编译。
#
# 与上游 msojocs/wechat-web-devtools-linux 的差异：
#   - 内置 ARM64 补丁（Electron arm64 下载地址、arm64 的 Node 对齐到 Electron 36 的 Node 22、
#     float-pigment 取 arm64 产物、native-keymap 绕过 pkg-config、arm64 跳过只有 x64 的 Skyline 运行时），
#     不需要另外 clone 补丁仓库；已针对上游 2.02.2609250 校验补丁可应用
#   - 补丁与上游最新代码不匹配时，自动回退到已验证提交再打补丁
#   - 构建完成后自动组装成官方发布包的目录结构并打包、生成校验值
#
# 用法：
#   bash build-arm64-package.sh                                 # 产物在 ./dist
#   bash build-arm64-package.sh --mirror                        # 国内网络：Electron 走 npmmirror
#   bash build-arm64-package.sh --proxy http://10.0.0.1:7890    # 走代理
#   bash build-arm64-package.sh --out /data/dist                # 指定产物目录
#   bash build-arm64-package.sh --ref 2.02.2609250              # 指定上游分支/提交
#   bash build-arm64-package.sh --clean                         # 清源码与缓存后全新构建
#
# 依赖（Debian/Ubuntu）：
#   sudo apt install -y git curl wget tar unzip xz-utils p7zip-full build-essential \
#        python3 pkg-config libkrb5-dev libssh2-1-dev libx11-dev libxkbfile-dev nodejs npm
#   Node.js 需 18+（推荐 22 LTS）。磁盘需约 8GB 空闲。
#
set -euo pipefail

UPSTREAM_REPO="https://github.com/msojocs/wechat-web-devtools-linux.git"
UPSTREAM_BRANCH="electron"
# 已验证可构建的补丁基准提交：补丁打不上最新上游代码时回退到这里
KNOWN_GOOD_REF="d42c740add163bfb96dfb1b81c570e0917ae51e8"
# 补丁基于 hixyl/wechat-web-devtools-linux-arm 的 arm64.patch，已针对上游当前代码重做并补了两处 arm64 问题；
# 用 base64 原样嵌入，运行时先校验 sha256，脚本被截断/改坏会立即报错
PATCH_SHA256="75846e35a3b0564a8ecd48107daf496b764ebb164dc1123cf072be264a4aadc8"

WORK_DIR="${HOME}/.cache/wechat-wdt"
SRC_DIR="${WORK_DIR}/src"
STAGE_ROOT="${WORK_DIR}/stage"
OUT_DIR="$(pwd)/dist"
TARGET_REF=""
USE_MIRROR=0
DO_CLEAN=0

log()  { printf '\033[36m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[42;37m OK \033[0m %s\n' "$*"; }
warn() { printf '\033[33m[警告]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[41;37m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)     OUT_DIR="$2"; shift 2 ;;
    --ref)     TARGET_REF="$2"; shift 2 ;;
    --mirror)  USE_MIRROR=1; shift ;;
    --proxy)   export https_proxy="$2" http_proxy="$2" HTTPS_PROXY="$2" HTTP_PROXY="$2"; shift 2 ;;
    --clean)   DO_CLEAN=1; shift ;;
    --resume)  shift ;;   # 默认就是增量续跑，保留兼容
    -h|--help) sed -n '2,28p' "$0"; exit 0 ;;
    *) die "未知参数: $1（用 -h 看用法）" ;;
  esac
done

# --out 允许传相对路径，但下面会 cd 进源码目录，打包时相对路径就会指错地方
# （表现为 tar: dist/xxx.tar.gz: Cannot open: No such file or directory），先固化为绝对路径
case "$OUT_DIR" in
  /*) ;;
  *)  OUT_DIR="$(pwd)/${OUT_DIR#./}" ;;
esac

# ---------------- 环境检查 ----------------
ARCH="$(uname -m)"
case "$ARCH" in
  aarch64|arm64) ;;
  *) die "本机架构是 ${ARCH}，本脚本只能在 aarch64/ARM64 上原生构建。
   若手头没有 ARM 机器，改用 GitHub Actions 的 arm64 runner（见 .github/workflows/build-arm64.yml）。" ;;
esac

MISSING=""
for c in git curl wget tar unzip g++ make node npm python3; do
  command -v "$c" >/dev/null 2>&1 || MISSING="${MISSING} $c"
done
if ! command -v 7z >/dev/null 2>&1 && ! command -v 7zz >/dev/null 2>&1; then
  MISSING="${MISSING} 7z(p7zip-full)"
fi
if [[ -n "$MISSING" ]]; then
  die "缺少构建依赖:${MISSING}
   sudo apt install -y git curl wget tar unzip xz-utils p7zip-full build-essential \\
        python3 pkg-config libkrb5-dev libssh2-1-dev libx11-dev libxkbfile-dev nodejs npm"
fi

NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"
[[ "$NODE_MAJOR" -ge 18 ]] || die "Node.js 版本过低（当前 $(node -v)），需要 18+，推荐 22 LTS"

log "架构 ${ARCH} / Node $(node -v) / npm $(npm -v)"

# python2 补齐：node-gyp 老脚本仍会找 python2
if ! command -v python2 >/dev/null 2>&1; then
  SHIM_DIR="${WORK_DIR}/shim"
  mkdir -p "$SHIM_DIR"
  printf '#!/bin/sh\nexec python3 "$@"\n' > "$SHIM_DIR/python2.7"
  chmod +x "$SHIM_DIR/python2.7"
  ln -sf python2.7 "$SHIM_DIR/python2"
  export PATH="$SHIM_DIR:$PATH"
  log "已创建 python2 -> python3 兼容壳"
fi

if [[ "$DO_CLEAN" == "1" ]]; then
  log "清理旧源码与缓存 ..."
  rm -rf "$SRC_DIR" "$STAGE_ROOT"
fi

mkdir -p "$WORK_DIR" "$OUT_DIR"

# ---------------- 取上游源码 ----------------
if [[ -d "$SRC_DIR/.git" ]]; then
  log "更新上游源码 ..."
  git -C "$SRC_DIR" fetch -q --depth 1 origin "${TARGET_REF:-$UPSTREAM_BRANCH}"
  git -C "$SRC_DIR" checkout -q -f FETCH_HEAD
  git -C "$SRC_DIR" reset -q --hard FETCH_HEAD
  # 只清掉源码区的多余文件，保留 cache/tmp 与已构建产物（electron/resources/node），
  # 否则每次重跑都会退化成全新构建
  git -C "$SRC_DIR" clean -q -fd -e cache -e tmp -e electron -e resources -e node
else
  log "克隆上游源码（${UPSTREAM_REPO} ${TARGET_REF:-$UPSTREAM_BRANCH}）..."
  git clone -q --single-branch --branch "$UPSTREAM_BRANCH" --depth 1 "$UPSTREAM_REPO" "$SRC_DIR"
  # --ref 支持分支名或提交号，统一走 fetch + checkout
  if [[ -n "$TARGET_REF" && "$TARGET_REF" != "$UPSTREAM_BRANCH" ]]; then
    git -C "$SRC_DIR" fetch -q --depth 1 origin "$TARGET_REF" || die "--ref $TARGET_REF 拉取失败，检查分支/提交号"
    git -C "$SRC_DIR" checkout -q -f FETCH_HEAD
  fi
fi
cd "$SRC_DIR"
log "上游提交: $(git rev-parse --short HEAD)"

# ---------------- 应用 ARM64 补丁（base64 原样还原） ----------------
PATCH_FILE="${WORK_DIR}/arm64.patch"
base64 -d > "$PATCH_FILE" <<'B64'
ZGlmZiAtLWdpdCBhL2NvbmYvY29uZmlnLmpzb24gYi9jb25mL2NvbmZpZy5qc29uCmluZGV4IDYz
ZGE5ODkuLjk3NTY4MWEgMTAwNjQ0Ci0tLSBhL2NvbmYvY29uZmlnLmpzb24KKysrIGIvY29uZi9j
b25maWcuanNvbgpAQCAtNCw2ICs0LDEwIEBACiAgICAgICAgICAgICAieDY0IjogewogICAgICAg
ICAgICAgICAgICJ2ZXJzaW9uIjogIjM2LjYuMCIsCiAgICAgICAgICAgICAgICAgInRlbXBsYXRl
IjogImh0dHBzOi8vZ2l0aHViLmNvbS9lbGVjdHJvbi9lbGVjdHJvbi9yZWxlYXNlcy9kb3dubG9h
ZC92JHt2ZXJzaW9ufS9lbGVjdHJvbi12JHt2ZXJzaW9ufS1saW51eC14NjQuemlwIgorICAgICAg
ICAgICAgfSwKKyAgICAgICAgICAgICJhcm02NCI6IHsKKyAgICAgICAgICAgICAgICAidmVyc2lv
biI6ICIzNi42LjAiLAorICAgICAgICAgICAgICAgICJ0ZW1wbGF0ZSI6ICJodHRwczovL2dpdGh1
Yi5jb20vZWxlY3Ryb24vZWxlY3Ryb24vcmVsZWFzZXMvZG93bmxvYWQvdiR7dmVyc2lvbn0vZWxl
Y3Ryb24tdiR7dmVyc2lvbn0tbGludXgtYXJtNjQuemlwIgogICAgICAgICAgICAgfQogICAgICAg
ICB9CiAgICAgfSwKQEAgLTExLDcgKzE1LDcgQEAKICAgICAgICAgInZlcnNpb25zIjogewogICAg
ICAgICAgICAgIng2NCI6ICIyMi4xNi4wIiwKICAgICAgICAgICAgICJsb29uZ2FyY2g2NCI6ICIx
OC4yMC40IiwKLSAgICAgICAgICAgICJhcm02NCI6ICIxNi4xMy4xIgorICAgICAgICAgICAgImFy
bTY0IjogIjIyLjE2LjAiCiAgICAgICAgIH0KICAgICB9LAogICAgICJjb21waWxlciI6IHsKZGlm
ZiAtLWdpdCBhL3Rvb2xzL2ZpeC1vdGhlci5zaCBiL3Rvb2xzL2ZpeC1vdGhlci5zaAppbmRleCA3
NzdiNzU5Li5mNDM0ZmU4IDEwMDY0NAotLS0gYS90b29scy9maXgtb3RoZXIuc2gKKysrIGIvdG9v
bHMvZml4LW90aGVyLnNoCkBAIC0xMiw4ICsxMiwxNSBAQCBwYWNrYWdlX2Rpcj0iJHJvb3RfZGly
L3Jlc291cmNlcy9hcHAuYXNhci51bnBhY2tlZCIKIAogIyBTa3lsaW5l6Kej5p6Q5o+S5Lu25L+u
5aSNCiBmbG9hdF9waWdtZW50X3ZlcnNpb249ImNvbnRpbnVvdXMiCisjIGFybTY0IOmcgOimgSBh
cm02NC1nbnUg55qEIGZsb2F0LXBpZ21lbnTvvIzkuIrmuLjpu5jorqTlj6rlj5YgeDY0CitmcF9h
cmNoPSQobm9kZSAiJHJvb3RfZGlyL3Rvb2xzL3BhcnNlLWNvbmZpZy5qcyIgLS1nZXQtYXJjaCkK
K2lmIFsgIiRmcF9hcmNoIiA9ICJhcm02NCIgXTsgdGhlbgorICBmcF9zdWZmaXg9ImFybTY0LWdu
dSIKK2Vsc2UKKyAgZnBfc3VmZml4PSJ4NjQtZ251IgorZmkKIGlmIFsgISAtZiAiJHtzcmNkaXJ9
L2NhY2hlL2Zsb2F0LXBpZ21lbnQtJHtmbG9hdF9waWdtZW50X3ZlcnNpb259Lm5vZGUiIF07dGhl
bgotICB3Z2V0IC1jICJodHRwczovL2dpdGh1Yi5jb20vbXNvam9jcy9mbG9hdC1waWdtZW50LXJ1
c3QvcmVsZWFzZXMvZG93bmxvYWQvJHtmbG9hdF9waWdtZW50X3ZlcnNpb259L2Zsb2F0LXBpZ21l
bnQubGludXgteDY0LWdudS5ub2RlIiAtTyAiJHtzcmNkaXJ9L2NhY2hlL2Zsb2F0LXBpZ21lbnQt
JHtmbG9hdF9waWdtZW50X3ZlcnNpb259Lm5vZGUudG1wIgorICB3Z2V0IC1jICJodHRwczovL2dp
dGh1Yi5jb20vbXNvam9jcy9mbG9hdC1waWdtZW50LXJ1c3QvcmVsZWFzZXMvZG93bmxvYWQvJHtm
bG9hdF9waWdtZW50X3ZlcnNpb259L2Zsb2F0LXBpZ21lbnQubGludXgtJHtmcF9zdWZmaXh9Lm5v
ZGUiIC1PICIke3NyY2Rpcn0vY2FjaGUvZmxvYXQtcGlnbWVudC0ke2Zsb2F0X3BpZ21lbnRfdmVy
c2lvbn0ubm9kZS50bXAiCiAgIG12ICIke3NyY2Rpcn0vY2FjaGUvZmxvYXQtcGlnbWVudC0ke2Zs
b2F0X3BpZ21lbnRfdmVyc2lvbn0ubm9kZS50bXAiICIke3NyY2Rpcn0vY2FjaGUvZmxvYXQtcGln
bWVudC0ke2Zsb2F0X3BpZ21lbnRfdmVyc2lvbn0ubm9kZSIKIGZpCiBybSAtZiAiJHtwYWNrYWdl
X2Rpcn0vbm9kZV9tb2R1bGVzL25vZGUtZmxvYXQtcGlnbWVudC1jc3MvZmxvYXQtcGlnbWVudC1j
c3MtZm9yLW5vZGVqcy5ub2RlIiAiJHtwYWNrYWdlX2Rpcn0vbm9kZV9tb2R1bGVzL25vZGUtZmxv
YXQtcGlnbWVudC1jc3MvZmxvYXQtcGlnbWVudC1jc3MtZm9yLW53anMubm9kZSIKZGlmZiAtLWdp
dCBhL3Rvb2xzL3BhdGNoLXNreWxpbmUuc2ggYi90b29scy9wYXRjaC1za3lsaW5lLnNoCmluZGV4
IGM3YmM4NTguLjJjZmNhNjkgMTAwNjQ0Ci0tLSBhL3Rvb2xzL3BhdGNoLXNreWxpbmUuc2gKKysr
IGIvdG9vbHMvcGF0Y2gtc2t5bGluZS5zaApAQCAtNiw2ICs2LDE0IEBAIHNldCAtZXgKIHJvb3Rf
ZGlyPSQoY2QgIiQoZGlybmFtZSAiJDAiKS8uLiIgJiYgcHdkIC1QKQogY2FjaGVfZGlyPSIkcm9v
dF9kaXIvY2FjaGUvc2t5bGluZSIKIAorIyDkuIrmuLggc2t5bGluZS1saW51eCDlj6rlj5HluIMg
eDY0IOi/kOihjOaXtu+8m2FybTY0IOS4i+i3s+i/h++8jAorIyDlkKbliJnkvJrmioogeDY0IOea
hCBza3lsaW5lLm5vZGUgLyBsaWJmbHV0dGVyX2VuZ2luZS5zbyDmi7fov5vljIXph4zvvIzov5Do
oYzliLAgU2t5bGluZSDpobnnm67ml7bltKnmuoMKK3NreWxpbmVfYXJjaD0kKG5vZGUgIiRyb290
X2Rpci90b29scy9wYXJzZS1jb25maWcuanMiIC0tZ2V0LWFyY2ggIiRAIikKK2lmIFsgIiRza3ls
aW5lX2FyY2giICE9ICJ4NjQiIF07IHRoZW4KKyAgICBlY2hvICJza2lwIHNreWxpbmUgcGF0Y2g6
IOW9k+WJjeaetuaehCAke3NreWxpbmVfYXJjaH0g5rKh5pyJIHNreWxpbmUg6L+Q6KGM5pe2Igor
ICAgIGV4aXQgMAorZmkKKwogaWYgWyAtZCAiJHJvb3RfZGlyL3Jlc291cmNlcy9hcHAuYXNhci51
bnBhY2tlZCIgXTsgdGhlbgogICAgIHJlc291cmNlcz0iJHJvb3RfZGlyL3Jlc291cmNlcy9hcHAu
YXNhci51bnBhY2tlZCIKIGVsc2UKZGlmZiAtLWdpdCBhL3Rvb2xzL3JlYnVpbGQtbm9kZS1tb2R1
bGVzLnNoIGIvdG9vbHMvcmVidWlsZC1ub2RlLW1vZHVsZXMuc2gKaW5kZXggNWU2OWExZS4uMTlh
OGRkYSAxMDA2NDQKLS0tIGEvdG9vbHMvcmVidWlsZC1ub2RlLW1vZHVsZXMuc2gKKysrIGIvdG9v
bHMvcmVidWlsZC1ub2RlLW1vZHVsZXMuc2gKQEAgLTI4OSw2ICsyODksNTcgQEAgZmkKIAogY2Qg
IiR7cGFja2FnZV9kaXJ9L25vZGVfbW9kdWxlc190bXAvbm9kZV9tb2R1bGVzIgogCisjIGFybTY0
IOeOr+Wig+W4uOe8uiBwa2ctY29uZmlnIOaPj+i/sO+8jG5hdGl2ZS1rZXltYXAg55u05o6l6ZO+
5o6l57O757ufIFgxMSAvIHhrYmZpbGUKK2lmIFsgLWYgIm5hdGl2ZS1rZXltYXAvYmluZGluZy5n
eXAiIF07IHRoZW4KK2NhdCA+ICJuYXRpdmUta2V5bWFwL2JpbmRpbmcuZ3lwIiA8PCdHWVAnCit7
CisgICJ0YXJnZXRzIjogWworICAgIHsKKyAgICAgICJ0YXJnZXRfbmFtZSI6ICJrZXltYXBwaW5n
IiwKKyAgICAgICJzb3VyY2VzIjogWworICAgICAgICAic3JjL3N0cmluZ19jb252ZXJzaW9uLmNj
IiwKKyAgICAgICAgInNyYy9rZXltYXBwaW5nLmNjIgorICAgICAgXSwKKyAgICAgICdjZmxhZ3Mn
OiBbCisgICAgICAgICctTzInLCAnLWZzdGFjay1wcm90ZWN0b3Itc3Ryb25nJworICAgICAgXSwK
KyAgICAgICJjb25kaXRpb25zIjogWworICAgICAgICBbJ09TPT0ibGludXgiJywgeworICAgICAg
ICAgICJzb3VyY2VzIjogWworICAgICAgICAgICAgImRlcHMvY2hyb21pdW0veC9rZXlzeW1fdG9f
dW5pY29kZS5jYyIsCisgICAgICAgICAgICAic3JjL2tleWJvYXJkX3guY2MiCisgICAgICAgICAg
XSwKKyAgICAgICAgICAiaW5jbHVkZV9kaXJzIjogWworICAgICAgICAgICAgIi91c3IvaW5jbHVk
ZSIKKyAgICAgICAgICBdLAorICAgICAgICAgICJsaWJyYXJpZXMiOiBbCisgICAgICAgICAgICAi
LUwvdXNyL2xpYiIsCisgICAgICAgICAgICAiLWxYMTEiLAorICAgICAgICAgICAgIi1seGtiZmls
ZSIKKyAgICAgICAgICBdCisgICAgICAgIH1dLAorICAgICAgICBbJ09TPT0id2luIicsIHsKKyAg
ICAgICAgICAic291cmNlcyI6IFsKKyAgICAgICAgICAgICJzcmMva2V5Ym9hcmRfd2luLmNjIgor
ICAgICAgICAgIF0KKyAgICAgICAgfV0sCisgICAgICAgIFsnT1M9PSJtYWMiJywgeworICAgICAg
ICAgICJzb3VyY2VzIjogWworICAgICAgICAgICAgInNyYy9rZXlib2FyZF9tYWMubW0iCisgICAg
ICAgICAgXSwKKyAgICAgICAgICAnbGlua19zZXR0aW5ncycgOiB7CisgICAgICAgICAgICAnbGli
cmFyaWVzJyA6IFsKKyAgICAgICAgICAgICAgJy1mcmFtZXdvcmsgQ29jb2EnCisgICAgICAgICAg
ICBdCisgICAgICAgICAgfQorICAgICAgICB9XQorICAgICAgXQorICAgIH0KKyAgXQorfQorR1lQ
CitmaQorCiBub2RlX3ZlcnNpb249JChub2RlICIkcm9vdF9kaXIvdG9vbHMvcGFyc2UtY29uZmln
LmpzIiAtLWdldC1ub2RlLXZlcnNpb24gIiRAIikKIGVsZWN0cm9uX3ZlcnNpb249JChub2RlICIk
cm9vdF9kaXIvdG9vbHMvcGFyc2UtY29uZmlnLmpzIiAtLWdldC1lbGVjdHJvbi12ZXJzaW9uICIk
QCIpCiBjb25maWd1cmVfYXJncz0oCg==
B64

ACTUAL_SHA="$(sha256sum "$PATCH_FILE" | cut -d' ' -f1)"
[[ "$ACTUAL_SHA" == "$PATCH_SHA256" ]] || die "补丁还原校验失败（得到 ${ACTUAL_SHA}），脚本可能被截断，请重新下载"
ok "补丁还原校验通过"

log "应用 ARM64 补丁 ..."
if git apply -p1 --check --whitespace=nowarn "$PATCH_FILE" 2>/dev/null; then
  git apply -p1 --whitespace=nowarn "$PATCH_FILE"
  ok "补丁已应用于上游最新代码 ($(git rev-parse --short HEAD))"
else
  warn "补丁与上游最新代码不匹配，回退到已验证提交 ${KNOWN_GOOD_REF:0:8} ..."
  git fetch -q --depth 1 origin "$KNOWN_GOOD_REF"
  git checkout -q -f FETCH_HEAD
  git clean -q -fd -e cache -e tmp -e electron -e resources -e node
  git apply -p1 --whitespace=nowarn "$PATCH_FILE" \
    || die "补丁在回退提交上仍无法应用，请把上面的 git apply 报错发出来"
  ok "补丁已应用于回退提交 $(git rev-parse --short HEAD)"
fi

# ---------------- 可选：Electron 走国内镜像 ----------------
if [[ "$USE_MIRROR" == "1" ]]; then
  log "把 Electron arm64 下载地址切到 npmmirror ..."
  node - <<'NODE'
const fs = require('fs');
const p = 'conf/config.json';
const c = JSON.parse(fs.readFileSync(p, 'utf8'));
c.electron.urls.arm64.template =
  'https://cdn.npmmirror.com/binaries/electron/${version}/electron-v${version}-linux-arm64.zip';
fs.writeFileSync(p, JSON.stringify(c, null, 4) + '\n');
NODE
  log "当前 Electron 地址: $(node tools/parse-config.js --get-electron-url)"
fi

# ---------------- 构建 ----------------
export npm_config_prefix="${SRC_DIR}/cache/npm/node_global"
export npm_config_cache="${SRC_DIR}/cache/npm/node_cache"
export NODEGIT_SKIP_TESTS=1
export PATH="${npm_config_prefix}/bin:${PATH}"

log "开始构建（首次 10~30 分钟；中断后重跑会从中断步骤继续）..."
"${SRC_DIR}/tools/setup-wechat-devtools.sh"

[[ -x "${SRC_DIR}/bin/wechat-devtools" ]] || die "构建流程结束但缺少 bin/wechat-devtools，构建未成功"

# ---------------- 组装 + 打包 ----------------
VERSION="$(node -p "require('${SRC_DIR}/resources/app/package.json').version" 2>/dev/null || true)"
[[ -n "$VERSION" ]] || VERSION="$(node "${SRC_DIR}/tools/parse-config.js" --get-devtools-version 2>/dev/null || true)"
[[ -n "$VERSION" ]] || VERSION="$(date +%Y%m%d)"
PKG_NAME="WeChat_Dev_Tools_v${VERSION}"
STAGE="${STAGE_ROOT}/${PKG_NAME}"

log "组装发布目录（开发者工具 ${VERSION}）..."
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE"
cp -a "${SRC_DIR}/bin"       "$STAGE/bin"
cp -a "${SRC_DIR}/electron"  "$STAGE/electron"
cp -a "${SRC_DIR}/resources" "$STAGE/resources"
mkdir -p "$STAGE/node" "$STAGE/res"
if [[ -d "${SRC_DIR}/node/bin" ]]; then
  cp -a "${SRC_DIR}/node/bin" "$STAGE/node/bin"
fi
if [[ -d "${SRC_DIR}/res/icons" ]]; then
  cp -a "${SRC_DIR}/res/icons" "$STAGE/res/icons"
fi

# 内置 node 放到 electron 目录，与官方包布局一致
if [[ -f "$STAGE/node/bin/node" ]]; then
  install -m 755 "$STAGE/node/bin/node" "$STAGE/electron/node"
fi

# electron/resources 若是绝对路径软链，改成相对链接，换机器才不失效
if [[ -L "$STAGE/electron/resources" ]]; then
  TGT="$(readlink "$STAGE/electron/resources")"
  if [[ "$TGT" = /* ]]; then
    ln -sfn ../resources "$STAGE/electron/resources"
  fi
fi

# 架构校验，防止误打出 x64 包
if command -v file >/dev/null 2>&1; then
  ARCH_INFO="$(file -b "$STAGE/electron/electron" 2>/dev/null || true)"
  case "$ARCH_INFO" in
    *aarch64*|*ARM*) ok "electron 架构校验通过: ${ARCH_INFO}" ;;
    "") warn "取不到 electron 架构信息，跳过校验" ;;
    *) die "打出来的 electron 不是 ARM64：${ARCH_INFO}" ;;
  esac
fi

log "压缩打包 ..."
mkdir -p "$OUT_DIR" || die "无法创建产物目录 ${OUT_DIR}"
TARBALL="${OUT_DIR}/${PKG_NAME}_aarch64_linux.tar.gz"
rm -f "$TARBALL" "${TARBALL}.sha256"
tar -czf "$TARBALL" -C "$STAGE_ROOT" "$PKG_NAME"
( cd "$OUT_DIR" && sha256sum "$(basename "$TARBALL")" > "$(basename "$TARBALL").sha256" )

echo
ok "构建完成"
printf '  版本      : %s\n' "$VERSION"
printf '  上游提交  : %s\n' "$(git -C "$SRC_DIR" rev-parse --short HEAD)"
printf '  产物      : %s  (%s)\n' "$TARBALL" "$(du -h "$TARBALL" | cut -f1)"
printf '  校验文件  : %s.sha256\n' "$TARBALL"
echo
cat <<EOF
下一步：拷到内网 ARM64 机器
  scp "${TARBALL}" 用户名@内网机器:/opt/
  # 内网机器上执行：
  cd /opt
  sha256sum -c $(basename "$TARBALL").sha256
  tar -xzf $(basename "$TARBALL")
  ./${PKG_NAME}/bin/wechat-devtools            # 需要图形界面（X11 / Wayland）
  # 想直接在终端敲命令启动：
  mkdir -p ~/.local/bin && ln -sf /opt/${PKG_NAME}/bin/wechat-devtools ~/.local/bin/wechat-devtools

源码与缓存保留在 ${WORK_DIR}，再跑一次本脚本即可增量更新到上游最新版。
EOF
