#!/bin/bash
# 打包「外幣匯率比價.app」：內建 Python 和 fxrank.py，別人拿到就能用，不需要另外安裝 Python。
# 用法：bash ~/Downloads/build_app.sh
# 需要：fxrank.py、FXRankApp.swift、build_app.sh 放在同一個資料夾；第一次要連網下載 Python（約 40 MB）。
set -euo pipefail
cd "$(dirname "$0")"

APP="外幣匯率比價.app"
ZIP="TW-FX-Rate.zip"   # GitHub 不接受中文附檔名，用英文；解壓縮後仍是「外幣匯率比價.app」
CACHE="$HOME/Library/Caches/fxrank-build"
PY_SERIES="3.12"
mkdir -p "${CACHE}"

for f in FXRankApp.swift fxrank.py; do
  [ -f "${f}" ] || { echo "❌ 找不到 ${f}，請把它跟 build_app.sh 放在同一個資料夾。"; exit 1; }
done

# ---------- 1. 下載可攜式 Python（只有第一次會下載，之後用快取） ----------
if ! ls "${CACHE}"/cpython-*-aarch64-apple-darwin-*.tar.gz >/dev/null 2>&1 || \
   ! ls "${CACHE}"/cpython-*-x86_64-apple-darwin-*.tar.gz >/dev/null 2>&1; then
  echo "① 下載可攜式 Python（python-build-standalone，第一次約需 1–2 分鐘）…"
  # 在 GitHub Actions 上執行時帶上權杖，避免 GitHub API 次數限制
  if [ -n "${GH_TOKEN:-}" ]; then
    curl -fsSL -H "Authorization: Bearer ${GH_TOKEN}" \
      "https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest" -o "${CACHE}/release.json"
  else
    curl -fsSL "https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest" -o "${CACHE}/release.json"
  fi
  /usr/bin/python3 - "${CACHE}/release.json" "${PY_SERIES}" > "${CACHE}/urls.txt" <<'PY'
import json, re, sys
rel = json.load(open(sys.argv[1]))
series = re.escape(sys.argv[2])
assets = {a["name"]: a["browser_download_url"] for a in rel["assets"]}
out = []
for arch in ("aarch64", "x86_64"):
    for flavor in ("install_only_stripped", "install_only"):
        pat = re.compile(rf"cpython-{series}\.\d+\+\d+-{arch}-apple-darwin-{flavor}\.tar\.gz$")
        hits = sorted(n for n in assets if pat.match(n))
        if hits:
            out.append(hits[-1] + "\t" + assets[hits[-1]])
            break
    else:
        sys.exit(f"release 裡找不到 {arch} 的 Python {sys.argv[2]}")
sums = [n + "\t" + u for n, u in assets.items() if n == "SHA256SUMS"]
print("\n".join(out + sums))
PY
  while IFS=$'\t' read -r name url; do
    echo "   下載 ${name}"
    curl -fL --progress-bar "${url}" -o "${CACHE}/${name}"
  done < "${CACHE}/urls.txt"

  if [ -f "${CACHE}/SHA256SUMS" ]; then
    echo "   檢查檔案完整性（SHA-256）…"
    for t in "${CACHE}"/cpython-*-apple-darwin-*.tar.gz; do
      name=$(basename "${t}")
      want=$(grep -F "${name}" "${CACHE}/SHA256SUMS" | awk '{print $1}' | head -1 || true)
      got=$(shasum -a 256 "${t}" | awk '{print $1}')
      if [ -z "${want}" ]; then
        echo "   （${name} 沒有對應的檢查碼，略過）"
      elif [ "${want}" != "${got}" ]; then
        echo "❌ ${name} 檢查碼不符，已刪除，請重新執行。"; rm -f "${t}"; exit 1
      fi
    done
  fi
else
  echo "① 使用已下載的 Python（快取：${CACHE}）"
fi
ARM_TGZ=$(ls "${CACHE}"/cpython-*-aarch64-apple-darwin-*.tar.gz | tail -1)
X86_TGZ=$(ls "${CACHE}"/cpython-*-x86_64-apple-darwin-*.tar.gz | tail -1)

# ---------- 2. 編譯 App（Apple 晶片＋Intel 通用） ----------
echo "② 編譯 App…"
rm -rf "${APP}" "${ZIP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources/python"
BUILD=$(mktemp -d)
swiftc -O -parse-as-library -target arm64-apple-macos13.0 FXRankApp.swift -o "${BUILD}/arm64" \
  -framework SwiftUI -framework AppKit -framework WebKit -framework MapKit -framework CoreLocation -framework UserNotifications
if swiftc -O -parse-as-library -target x86_64-apple-macos13.0 FXRankApp.swift -o "${BUILD}/x86_64" \
     -framework SwiftUI -framework AppKit -framework WebKit -framework MapKit -framework CoreLocation -framework UserNotifications 2>/dev/null; then
  lipo -create "${BUILD}/arm64" "${BUILD}/x86_64" -output "${APP}/Contents/MacOS/FXRank"
  ARCHS="arm64 x86_64"
else
  echo "   （Intel 版編譯失敗，這個 App 只能在 Apple 晶片的 Mac 上用）"
  cp "${BUILD}/arm64" "${APP}/Contents/MacOS/FXRank"
  ARCHS="arm64"
fi
rm -rf "${BUILD}"

# ---------- 3. 放入 Python 和 fxrank.py，刪掉用不到的部分 ----------
echo "③ 放入 Python 和 fxrank.py…"
for arch in ${ARCHS}; do
  dest="${APP}/Contents/Resources/python/${arch}"
  mkdir -p "${dest}"
  if [ "${arch}" = "arm64" ]; then tgz="${ARM_TGZ}"; else tgz="${X86_TGZ}"; fi
  tar -xzf "${tgz}" -C "${dest}" --strip-components 1
  lib=$(echo "${dest}"/lib/python3.*)
  rm -rf "${lib}"/{test,idlelib,tkinter,turtledemo,turtle.py,ensurepip,lib2to3,pydoc_data,venv} \
         "${lib}"/site-packages/* "${lib}"/config-* \
         "${dest}"/lib/{tcl,tk,itcl,thread}* "${dest}"/include "${dest}"/share
  find "${dest}" -name "__pycache__" -type d -prune -exec rm -rf {} +
  find "${lib}" -type d -name "tests" -prune -exec rm -rf {} +
done
cp fxrank.py "${APP}/Contents/Resources/fxrank.py"

cat > "${APP}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>FXRank</string>
  <key>CFBundleIdentifier</key><string>local.fxrank.app</string>
  <key>CFBundleName</key><string>外幣匯率比價</string>
  <key>CFBundleDisplayName</key><string>外幣匯率比價</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.3</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocationUsageDescription</key><string>用來找出你附近能換外幣的銀行分行。</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>用來找出你附近能換外幣的銀行分行。</string>
</dict>
</plist>
PLIST

# ---------- 4. 自我檢查（不能留下任何暫存檔，否則簽章會失效） ----------
echo "④ 自我檢查…"
HOST=$(uname -m)
PY="${APP}/Contents/Resources/python/${HOST}/bin/python3"
if [ -x "${PY}" ]; then
  PYTHONDONTWRITEBYTECODE=1 SSL_CERT_FILE=/etc/ssl/cert.pem "${PY}" -B -c "import ssl, json, zlib, http.cookiejar, html.parser, concurrent.futures; print('   Python', __import__('sys').version.split()[0], '模組正常')"
  PYTHONDONTWRITEBYTECODE=1 FXRANK_SETTINGS="$(mktemp -d)/fx_settings.json" \
    "${PY}" -B "${APP}/Contents/Resources/fxrank.py" --list-areas > /dev/null && echo "   fxrank.py 可正常執行"
else
  echo "   （這台 Mac 是 ${HOST}，略過自我檢查）"
fi
# 保險起見再清一次暫存檔
find "${APP}" -name "__pycache__" -type d -prune -exec rm -rf {} +
find "${APP}" -name ".DS_Store" -delete

# ---------- 5. 簽章（ad-hoc，先簽裡面的 Python，再簽整個 App，最後驗證） ----------
echo "⑤ 簽章…"
xattr -cr "${APP}"
find "${APP}/Contents/Resources/python" -type f \( -perm -u+x -o -name "*.so" -o -name "*.dylib" \) -print0 |
  while IFS= read -r -d '' f; do
    if file "${f}" | grep -q "Mach-O"; then codesign --force -s - "${f}" >/dev/null 2>&1 || true; fi
  done
codesign --force -s - "${APP}"
if codesign --verify --deep --strict "${APP}" 2>/dev/null; then
  echo "   簽章驗證通過"
else
  echo "❌ 簽章驗證失敗，請把這個畫面截圖回報"; codesign --verify --deep --strict --verbose=2 "${APP}"; exit 1
fi

# ---------- 6. 壓縮成可以分享的 zip ----------
ditto -c -k --norsrc --noextattr --noacl --keepParent "${APP}" "${ZIP}"
echo ""
echo "✅ 完成！"
echo "   App：$(pwd)/${APP}（$(du -sh "${APP}" | awk '{print $1}')）"
echo "   要分享給別人：傳 ${ZIP}（$(du -sh "${ZIP}" | awk '{print $1}')）"
echo "   第一次打開請在 Finder 對 App 按右鍵 →「打開」。"
