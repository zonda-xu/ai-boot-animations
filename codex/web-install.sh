#!/bin/zsh
# 安装 zonda-xu/ai-boot-animations 的 macOS 通用版。
set -eu

[[ "$(/usr/bin/uname -s)" == Darwin ]] || { print -u2 "需要 macOS 13 或更新版本。"; exit 1; }
system_version=$(/usr/bin/sw_vers -productVersion)
(( ${system_version%%.*} >= 13 )) || { print -u2 "需要 macOS 13 或更新版本。当前为 $system_version。"; exit 1; }

# 安装包提交的父提交是用于编译的源码。发布新版时一起更新提交号和下方两个校验值。
package_commit=7f22d537e27e644f051bf1c72aacdebb780f04fd
package_url="https://codeload.github.com/zonda-xu/ai-boot-animations/tar.gz/$package_commit"
work_dir=$(/usr/bin/mktemp -d)
trap '/bin/rm -rf "$work_dir"' EXIT
/bin/mkdir "$work_dir/package"
print "正在下载 Codex 开机动画 1.2.11…"
/usr/bin/curl --fail --silent --show-error --location --connect-timeout 15 --retry 3 --retry-all-errors \
    -o "$work_dir/package.tar.gz" "$package_url"
/usr/bin/tar -xzf "$work_dir/package.tar.gz" -C "$work_dir/package" --strip-components 1
cd "$work_dir/package"
/usr/bin/shasum -a 256 -c <<'CHECKSUMS'
190689626cfcaf86bd0292854afe59e01e2ee90acaaddee02b4afa8bc690ec43  GPTBootAnimation.app/Contents/MacOS/GPTBootAnimation
89f8c6f6019d168034b216a928e996b7d25c07c9ea7be14684f9e4a5ad3fd72f  install.sh
CHECKSUMS
/usr/bin/codesign --verify --deep --strict GPTBootAnimation.app

installed="$HOME/Applications/GPTBootAnimation.app"
executable=Contents/MacOS/GPTBootAnimation
label=io.github.celestewynne0506-pixel.gpt-boot-animation
if [[ -x "$installed/$executable" && -f "$HOME/Library/LaunchAgents/$label.plist" ]] &&
    /usr/bin/cmp -s "GPTBootAnimation.app/$executable" "$installed/$executable" &&
    /usr/bin/codesign --verify --deep --strict "$installed" 2>/dev/null &&
    /bin/launchctl print "gui/$(/usr/bin/id -u)/$label" 2>/dev/null | /usr/bin/grep -Eq '^[[:space:]]*state = running$'; then
    print "已在运行相同版本的 Codex 开机动画。"
    exit 0
fi

/bin/zsh ./install.sh
