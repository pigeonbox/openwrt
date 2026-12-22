#!/bin/sh
# iStore 上架 review（linkease/istore-repo#810，reviewer jannson）修复的机械守卫。
#
# 两类缺陷都曾在真机上复现、而当时的 CI **全绿**（形态上属于「错了也不会有人喊」）：
#   ① procd **没有 args 参数**——`procd_set_param args` 被静默忽略 ⇒ p2pcweb 的
#      端口/令牌文件/接收目录参数全部丢失 ⇒ /beam 入口 503；
#   ② LuCI ACL 的 uci 项写成 `"^pigeonbox$"` 被当作普通通配规则 ⇒ 匹配不到配置名，
#      仅获本应用权限的用户读写不了配置（root 全权限会掩盖问题）。
#
# usage: check-istore-review.sh [--selfcheck]
#   --selfcheck: 用变异副本驱动判据自己（正常态绿、每类违规态红）⇒ 证明判据有牙齿。
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INIT_RELPATH="openwrt/pigeonbox.init"
ACL_RELPATH="luci/acl.d/luci-app-pigeonbox.json"
BUILD_IPK_RELPATH="scripts/build-ipk.sh"
BUILD_APK_RELPATH="scripts/build-apk.sh"
POSTRM_RELPATH="openwrt/pigeonbox.postrm"
PRERM_RELPATH="openwrt/pigeonbox.prerm"

check_tree() {
  root="$1"
  init="$root/$INIT_RELPATH"
  acl="$root/$ACL_RELPATH"
  ipk_build="$root/$BUILD_IPK_RELPATH"
  apk_build="$root/$BUILD_APK_RELPATH"
  postrm="$root/$POSTRM_RELPATH"
  prerm="$root/$PRERM_RELPATH"
  fail=0

  if [ ! -f "$init" ]; then
    echo "✗ 缺 $INIT_RELPATH"
    fail=1
  elif grep -n -E '^[[:space:]]*procd_set_param[[:space:]]+args([[:space:]]|$)' "$init"; then
    echo "✗ init 出现 procd_set_param args——procd 不支持该参数（会被静默忽略），参数必须并入 command"
    fail=1
  else
    echo "✓ init 无 procd_set_param args 调用"
  fi

  if [ ! -f "$acl" ]; then
    echo "✗ 缺 $ACL_RELPATH"
    fail=1
  elif grep -n '"uci"[[:space:]]*:[[:space:]]*\[[^]]*\^' "$acl"; then
    echo "✗ ACL uci 项含 ^…$ 形态——LuCI 按普通通配处理、匹配不到配置名，应写 \"pigeonbox\""
    fail=1
  else
    echo "✓ ACL uci 项无 ^…$ 形态"
  fi

  if [ -f "$acl" ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$acl" 2>/dev/null; then
    echo "✓ ACL JSON 可解析"
  else
    echo "✗ ACL JSON 解析失败（或文件缺失）"
    fail=1
  fi

  # ③ IPK 卸载清理 /etc/rc.d 自启链接（postrm 存在 + 打包进控制区 + 有清理语句）
  if [ ! -f "$postrm" ]; then
    echo "✗ 缺 $POSTRM_RELPATH"
    fail=1
  elif grep -qE 'rm -f /etc/rc\.d/.*pigeonbox' "$postrm"; then
    echo "✓ postrm 清理 /etc/rc.d 自启链接"
  else
    echo "✗ postrm 未清理 /etc/rc.d 自启链接（卸载会残留悬空启动链接）"
    fail=1
  fi
  if [ -f "$ipk_build" ] && grep -qE 'pigeonbox\.postrm.*CONTROL/postrm' "$ipk_build"; then
    echo "✓ build-ipk 把 postrm 装进控制区"
  else
    echo "✗ build-ipk 未把 postrm 装进控制区（CONTROL/postrm）"
    fail=1
  fi

  # ④ APK 卸载钩子（pre-deinstall 停服 + post-deinstall 清链接；两个打包分支都要挂）
  if [ -f "$prerm" ] && grep -q '/etc/init.d/pigeonbox stop' "$prerm"; then
    echo "✓ pre-deinstall/prerm 停服语句在位"
  else
    echo "✗ prerm 缺 /etc/init.d/pigeonbox stop（APK pre-deinstall 无法停服）"
    fail=1
  fi
  n_pre=0
  n_post=0
  if [ -f "$apk_build" ]; then
    n_pre=$(grep -c -- '--script "pre-deinstall:' "$apk_build" || true)
    n_post=$(grep -c -- '--script "post-deinstall:' "$apk_build" || true)
  fi
  if [ "$n_pre" -ge 2 ]; then
    echo "✓ build-apk 两个打包分支都挂 pre-deinstall"
  else
    echo "✗ build-apk 缺 pre-deinstall 钩子（APK 卸载不会停服）"
    fail=1
  fi
  if [ "$n_post" -ge 2 ]; then
    echo "✓ build-apk 两个打包分支都挂 post-deinstall"
  else
    echo "✗ build-apk 缺 post-deinstall 钩子（APK 卸载残留自启链接）"
    fail=1
  fi

  return "$fail"
}

selfcheck() {
  tmp="$(mktemp -d)" || exit 1
  OK=0
  # 成功哨兵（hub 门禁 check-shell-trap-exit-code.sh）：trap 必须保留退出码。
  # rc=0 且 OK≠1 ⇒ 没跑到结尾却没留失败码（bash 3.2 未定义变量坑）⇒ 判失败。
  # shellcheck disable=SC2154  # rc/OK 在 trap 体内引用，静态看不见
  trap 'rc=$?; rm -rf "$tmp"; if [ "$rc" -ne 0 ]; then exit "$rc"; fi; if [ "${OK:-0}" != 1 ]; then exit 1; fi; exit 0' EXIT
  mkdir -p "$tmp/openwrt" "$tmp/luci/acl.d" "$tmp/scripts"
  copy_all() {
    cp "$ROOT/$INIT_RELPATH" "$tmp/$INIT_RELPATH"
    cp "$ROOT/$ACL_RELPATH" "$tmp/$ACL_RELPATH"
    cp "$ROOT/$POSTRM_RELPATH" "$tmp/$POSTRM_RELPATH"
    cp "$ROOT/$PRERM_RELPATH" "$tmp/$PRERM_RELPATH"
    cp "$ROOT/$BUILD_IPK_RELPATH" "$tmp/$BUILD_IPK_RELPATH"
    cp "$ROOT/$BUILD_APK_RELPATH" "$tmp/$BUILD_APK_RELPATH"
  }

  ok=0

  # 正常态：与仓内同款 ⇒ 必须绿
  copy_all
  if check_tree "$tmp" >/dev/null; then
    echo "✓ 正常态 ⇒ 绿（判据不会无脑报红）"
  else
    echo "✗ 正常态被误判红"
    ok=1
  fi

  # 变异①：重新引入 procd_set_param args ⇒ init 判据必须红
  printf '\tprocd_set_param args --lost\n' >>"$tmp/$INIT_RELPATH"
  if check_tree "$tmp" >/dev/null; then
    echo "✗ 「procd_set_param args」未被判红"
    ok=1
  else
    echo "✓ 「procd_set_param args」⇒ 判红"
  fi
  cp "$ROOT/$INIT_RELPATH" "$tmp/$INIT_RELPATH"

  # 变异②：ACL uci 项退回 ^pigeonbox$ ⇒ ACL 判据必须红
  sed 's/"uci": \["pigeonbox"\]/"uci": ["^pigeonbox$"]/' "$ROOT/$ACL_RELPATH" >"$tmp/$ACL_RELPATH"
  if check_tree "$tmp" >/dev/null; then
    echo "✗ 「uci ^pigeonbox\$」未被判红"
    ok=1
  else
    echo "✓ 「uci ^pigeonbox\$」⇒ 判红"
  fi

  # 变异③：ACL JSON 损坏 ⇒ JSON 判据必须红
  printf '{broken\n' >"$tmp/$ACL_RELPATH"
  if check_tree "$tmp" >/dev/null; then
    echo "✗ 「ACL JSON 损坏」未被判红"
    ok=1
  else
    echo "✓ 「ACL JSON 损坏」⇒ 判红"
  fi

  copy_all
  # 变异④：postrm 去掉 rc.d 清理行 ⇒ 必须红
  grep -v 'rm -f /etc/rc\.d/' "$ROOT/$POSTRM_RELPATH" >"$tmp/$POSTRM_RELPATH" || true
  if check_tree "$tmp" >/dev/null; then
    echo "✗ 「postrm 不清理 rc.d」未被判红"
    ok=1
  else
    echo "✓ 「postrm 不清理 rc.d」⇒ 判红"
  fi

  copy_all
  # 变异⑤：build-ipk 不装 postrm ⇒ 必须红
  grep -v 'pigeonbox\.postrm.*CONTROL/postrm' "$ROOT/$BUILD_IPK_RELPATH" >"$tmp/$BUILD_IPK_RELPATH" || true
  if check_tree "$tmp" >/dev/null; then
    echo "✗ 「build-ipk 缺 postrm 安装」未被判红"
    ok=1
  else
    echo "✓ 「build-ipk 缺 postrm 安装」⇒ 判红"
  fi

  copy_all
  # 变异⑥：build-apk 不挂 pre-deinstall ⇒ 必须红
  grep -v -- '--script "pre-deinstall:' "$ROOT/$BUILD_APK_RELPATH" >"$tmp/$BUILD_APK_RELPATH" || true
  if check_tree "$tmp" >/dev/null; then
    echo "✗ 「build-apk 缺 pre-deinstall」未被判红"
    ok=1
  else
    echo "✓ 「build-apk 缺 pre-deinstall」⇒ 判红"
  fi

  copy_all
  # 变异⑦：build-apk 不挂 post-deinstall ⇒ 必须红
  grep -v -- '--script "post-deinstall:' "$ROOT/$BUILD_APK_RELPATH" >"$tmp/$BUILD_APK_RELPATH" || true
  if check_tree "$tmp" >/dev/null; then
    echo "✗ 「build-apk 缺 post-deinstall」未被判红"
    ok=1
  else
    echo "✓ 「build-apk 缺 post-deinstall」⇒ 判红"
  fi

  if [ "$ok" -eq 0 ]; then
    echo "✓ 自证：正常态绿、每类违规态都红 ⇒ 判据有牙齿"
    OK=1
  fi
  return "$ok"
}

case "${1:-}" in
  --selfcheck)
    selfcheck
    ;;
  *)
    check_tree "$ROOT"
    ;;
esac
