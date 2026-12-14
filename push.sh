#!/usr/bin/env bash
# 一键推送到 Git 仓库（GitHub / GitLab / Bitbucket 均可）
# 用法：./push.sh https://github.com/你的用户名/仓库名.git
# 首次推送会弹出 GitHub 登录/凭据窗口，登录一次后 Windows 凭据管理器会记住。
set -euo pipefail
cd "$(dirname "$0")"

if [ -z "${1:-}" ]; then
  echo "用法: ./push.sh <仓库地址>"
  echo "例如: ./push.sh https://github.com/yourname/LivePusherPro-Build.git"
  echo ""
  echo "先在 GitHub 网页上新建一个空仓库（不要勾选 README/.gitignore），再把地址传进来。"
  exit 1
fi

git remote remove origin 2>/dev/null || true
git remote add origin "$1"
git branch -M main
echo "== 推送到 $1 =="
git push -u origin main
echo ""
echo "推送完成。接下来去 Codemagic：Add application → 选这个仓库 → Start new build → 选 ios-framework。"
