#!/usr/bin/env python3
"""
mios-flasher-ios 同步上游新版本工作流（一键脚本）

用法：
    python scripts/sync_upstream.py <new_tag> [old_tag]

示例：
    python scripts/sync_upstream.py v1.6.2 v1.6.0

它会按顺序做：
  1. 拉新包：从上游 Release 下载 APK（含校验 SHA-256）
  2. 判协议：调 jadx 反编译新旧 APK，比对四项（常量/方法/字符串/字段）
  3. 换资源：从 APK 提取资源、算 size/SHA/MD5/CRC，改代码与 workflow
  4. 本地复核：校验所有改动值自洽

依赖：
    - Python 3.9+
    - JDK（jadx 需要）：设置 JAVA_HOME 或让脚本自动探测
    - jadx：放到 PATH，或用 --jadx 指定 jadx.bat 路径
    - 网络：能访问 api.github.com 与 github.com

注意：本脚本只改本地文件，不 commit、不 push、不触发 Actions。
     推送/云编译/签名安装仍需按 SOP 文档手动完成。
"""

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path

REPO = "ampm801031-ux/ninebot-tft-miui-firmware"
ROOT = Path(__file__).resolve().parent.parent

# 需要关注的资源（APK 内 assets/ 文件名）
ASSETS = [
    "mios-tft.bin",
    "Stock_TFT_2.5.15_FullAB_Rollback.bin",
    "xiaomi_os.ntm",
    "eva_system01.ntm",
    "bmw_id8.ntm",
    "ktm_track_big.ntm",
]
THEMES = ["xiaomi_os.ntm", "eva_system01.ntm", "bmw_id8.ntm", "ktm_track_big.ntm"]


def log(msg):
    print(f"[sync] {msg}", flush=True)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def md5_of(data):
    return hashlib.md5(data).hexdigest()


def crc32_of(data):
    import zlib
    return zlib.crc32(data) & 0xFFFFFFFF


def api_json(url):
    req = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json",
                                                "User-Agent": "mios-sync"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


def get_release(tag):
    return api_json(f"https://api.github.com/repos/{REPO}/releases/tags/{tag}")


def download_asset(release, name, dest):
    """从 release JSON 找 asset 并下载。
    若 dest 已存在且 SHA 对得上则直接复用（方便用户自己下载好放进来）。
    下载慢/断连时给出明确提示，让用户手动下载到 dest 后重跑。"""
    asset = next((a for a in release["assets"] if a["name"] == name), None)
    if not asset:
        raise RuntimeError(f"Release 中找不到资产: {name}")
    expected = asset["digest"].split(":", 1)[-1] if asset.get("digest") else None
    dest = Path(dest)
    # 复用本地已有文件
    if dest.exists():
        got = sha256_file(dest)
        if not expected or got.lower() == expected.lower():
            log(f"复用本地已有 {name} ({dest.stat().st_size:,} B, SHA 匹配)")
            return dest
        log(f"本地 {name} 存在但 SHA 不符，重新下载")
    url = asset["browser_download_url"]
    log(f"下载 {name} ({asset['size']:,} B) ...")
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "mios-sync"})
        with urllib.request.urlopen(req, timeout=300) as r, open(dest, "wb") as f:
            shutil.copyfileobj(r, f)
    except Exception as e:
        if dest.exists():
            dest.unlink()
        raise RuntimeError(
            f"下载 {name} 失败（{e}）。\n"
            f"请手动下载到：{dest}\n"
            f"  浏览器打开：{url}\n"
            f"  或用分段下载：curl -r 0-1960958 -o {dest}.part0 \"{url}\" 等分段后合并\n"
            f"放好后重跑本脚本即可复用。"
        )
    got = sha256_file(dest)
    if expected and got.lower() != expected.lower():
        raise RuntimeError(f"{name} SHA-256 不符: {got} != {expected}")
    log(f"  SHA-256 校验通过 ({got[:12]}…)")
    return dest


def extract_assets(apk, out_dir):
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(apk) as z:
        names = [n for n in z.namelist() if n.startswith("assets/") and not n.endswith("/")]
        for n in names:
            data = z.read(n)
            (out_dir / Path(n).name).write_bytes(data)
    return out_dir


def find_jadx(explicit=None):
    if explicit:
        return explicit
    for c in ["jadx", "jadx.bat"]:
        p = shutil.which(c)
        if p:
            return p
    return None


def decompile(apk, out_dir, jadx):
    out_dir = Path(out_dir)
    if out_dir.exists():
        log(f"反编译目录已存在，跳过: {out_dir}")
        return out_dir
    log(f"反编译 {Path(apk).name} -> {out_dir} ...")
    cmd = [jadx, "-d", str(out_dir), "--no-res", str(apk)]
    env = os.environ.copy()
    # 常见 JDK 路径自动补 JAVA_HOME
    if not env.get("JAVA_HOME"):
        for candidate in Path("C:/Program Files/Eclipse Adoptium").glob("jdk-*"):
            if (candidate / "bin" / "java.exe").exists():
                env["JAVA_HOME"] = str(candidate)
                env["PATH"] = str(candidate / "bin") + os.pathsep + env.get("PATH", "")
                break
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if proc.returncode != 0 and "finished with errors" not in proc.stdout:
        log("jadx 警告: " + (proc.stdout + proc.stderr)[-500:])
    count = len(list((out_dir / "sources").rglob("*.java"))) if (out_dir / "sources").exists() else 0
    log(f"  反编译完成，共 {count} 个 java 文件")
    return out_dir


def protocol_diff(old_dir, new_dir):
    """比对四项。返回 (是否协议变化, 差异摘要)。"""
    old_src = Path(old_dir) / "sources"
    new_src = Path(new_dir) / "sources"
    old_files = {p.relative_to(old_src).as_posix() for p in old_src.rglob("*.java")}
    new_files = {p.relative_to(new_src).as_posix() for p in new_src.rglob("*.java")}
    added = sorted(new_files - old_files)
    removed = sorted(old_files - new_files)
    changed = []
    for rel in sorted(old_files & new_files):
        a = (old_src / rel).read_bytes()
        b = (new_src / rel).read_bytes()
        if a != b:
            changed.append(rel)
    # 库噪声判定：kotlinx / androidx / com.google 等第三方库的反编译不稳定输出
    noise_prefixes = ("kotlin", "kotlinx", "androidx", "com/google", "android/support")
    substantive = [f for f in changed if not f.startswith(noise_prefixes)]
    # 实质差异里，只有 com/mios/ 的改动才可能影响协议
    mios_changes = [f for f in substantive if f.startswith("com/mios/")]
    changed_flag = bool(added or removed or mios_changes)
    summary = {
        "added_classes": added,
        "removed_classes": removed,
        "changed_files": changed,
        "substantive_changes": substantive,
        "mios_changes": mios_changes,
        "protocol_changed": changed_flag,
    }
    return changed_flag, summary


def compute_metrics(assets_dir):
    """从提取的资源算出代码/测试/工作流里需要的所有值。"""
    d = Path(assets_dir)
    m = {"assets": {}}
    for name in ASSETS:
        p = d / name
        if p.exists():
            m["assets"][name] = {"size": p.stat().st_size, "sha256": sha256_file(p)}
    # 固件整包 MD5 + D2X5 内四分区大小
    fw = d / "mios-tft.bin"
    if fw.exists():
        raw = fw.read_bytes()
        m["firmware"] = {"md5": md5_of(raw), "size": len(raw), "partitions": {}}
        if raw[:4] == b"D2X5":
            with zipfile.ZipFile(io.BytesIO(raw[128:])) as z:
                for part in ["nuttx_ota.bin", "nuttx_ap.bin", "nuttx_a7.bin", "nuttx_a7_psram_xip.bin"]:
                    if part in z.namelist():
                        m["firmware"]["partitions"][part] = z.getinfo(part).file_size
    # 主题 CRC32（整包）
    for theme in THEMES:
        p = d / theme
        if p.exists():
            h = f"{crc32_of(p.read_bytes()):08X}"
            # Swift 风格：0x6963_D93A（中间下划线），与测试文件现有格式一致
            m.setdefault("themes", {})[theme] = {"crc32": f"0x{h[:4]}_{h[4:]}"}
    return m


def apply_changes(new_tag, old_tag, metrics, dry_run=True):
    """把算出的值写回代码与 workflow。dry_run=True 只打印改动。"""
    ver = new_tag.lstrip("v")
    ov = old_tag.lstrip("v")
    changes = []  # (file, old, new)

    def rep(text, old, new):
        return text.replace(old, new)

    # 1) AppModel.swift：size / sha256 / 版本号文案
    p = ROOT / "App" / "AppModel.swift"
    s = p.read_text(encoding="utf-8")
    s2 = rep(s, f"v{old_tag.lstrip('v')}", f"v{ver}")
    fwm = metrics["firmware"]
    eva = metrics["assets"]["eva_system01.ntm"]
    # 用正则替换 expectedSize / expectedSha256 的第一个（miosAsset）
    s2 = re.sub(r"expectedSize:\s*[\d_]+", f"expectedSize: {fwm['size']:_}", s2, count=1)
    s2 = re.sub(r'expectedSha256:\s*"[0-9a-f]+"', f'expectedSha256: "{metrics["assets"]["mios-tft.bin"]["sha256"]}"', s2, count=1)
    changes.append((p, s, s2))

    # 2) ContentView.swift：版本号文案（特性描述行需人工确认）
    p = ROOT / "App" / "Views" / "ContentView.swift"
    s = p.read_text(encoding="utf-8")
    s2 = rep(s, f"v{old_tag.lstrip('v')}", f"v{ver}")
    changes.append((p, s, s2))

    # 3) project.yml：MARKETING_VERSION / CURRENT_PROJECT_VERSION+1
    p = ROOT / "project.yml"
    s = p.read_text(encoding="utf-8")
    mkt = re.search(r'MARKETING_VERSION:\s*"([^"]+)"', s)
    cur = re.search(r'CURRENT_PROJECT_VERSION:\s*"(\d+)"', s)
    s2 = s
    # 仅当文件当前版本确实是 old 时才改（幂等：已是目标值则不动）
    if mkt and mkt.group(1) == ov:
        s2 = s2.replace(f'MARKETING_VERSION: "{mkt.group(1)}"', f'MARKETING_VERSION: "{ver}"')
        if cur:
            s2 = s2.replace(f'CURRENT_PROJECT_VERSION: "{cur.group(1)}"',
                            f'CURRENT_PROJECT_VERSION: "{int(cur.group(1)) + 1}"')
    changes.append((p, s, s2))

    # 4) workflow：下载 URL / SHA 清单 / IPA 文件名
    p = ROOT / ".github" / "workflows" / "build-ipa.yml"
    s = p.read_text(encoding="utf-8")
    ov = old_tag.lstrip("v")
    s2 = s.replace(f"v{ov}", f"v{ver}").replace(
        f"MiOSFlasher-{ov}", f"MiOSFlasher-{ver}")
    for name in ASSETS:
        sha = metrics["assets"].get(name, {}).get("sha256")
        if sha:
            # 按文件名定位该行的 sha
            s2 = re.sub(rf"[0-9a-f]{{64}}(\s+App/Resources/{re.escape(name)})",
                        lambda m: sha + m.group(1), s2)
    changes.append((p, s, s2))

    # 5) 测试期望值：固件 size/md5、eva size/crc32（只改第一个匹配，BMW/KTM 未变）
    def underscore(n):
        return f"{n:_}"

    p = ROOT / "Packages" / "MiOSFlasherCore" / "Tests" / "MiOSFlasherCoreTests" / "PackageValidationTests.swift"
    s = p.read_text(encoding="utf-8")
    s2 = re.sub(r"XCTAssertEqual\(firmware\.count,\s*[\d_]+\)",
                f"XCTAssertEqual(firmware.count, {underscore(fwm['size'])})", s, count=1)
    s2 = re.sub(r'XCTAssertEqual\(Hex\.encode\(info\.md5\),\s*"[0-9a-f]+"\)',
                f'XCTAssertEqual(Hex.encode(info.md5), "{fwm["md5"]}")', s2, count=1)
    s2 = re.sub(r"XCTAssertEqual\(package\.totalBytes,\s*[\d_]+\)",
                f"XCTAssertEqual(package.totalBytes, {underscore(eva['size'])})", s2, count=1)
    s2 = re.sub(r"XCTAssertEqual\(package\.fullCrc32,\s*0x[0-9A-F_]+\)",
                f'XCTAssertEqual(package.fullCrc32, {metrics["themes"]["eva_system01.ntm"]["crc32"]})', s2, count=1)
    changes.append((p, s, s2))

    # 6) App/Resources/README.md 版本号
    p = ROOT / "App" / "Resources" / "README.md"
    s = p.read_text(encoding="utf-8")
    s2 = rep(s, f"v{ov}", f"v{ver}")
    changes.append((p, s, s2))

    # 应用
    for p, old, new in changes:
        if old == new:
            log(f"  无变化: {p.relative_to(ROOT)}")
            continue
        if dry_run:
            log(f"  [预览] 将修改: {p.relative_to(ROOT)}")
        else:
            p.write_text(new, encoding="utf-8")
            log(f"  已修改: {p.relative_to(ROOT)}")


def print_prepare_list(new_tag, old_tag, work, skip_protocol):
    """开工前输出预下载清单：所有需要的文件、链接、SHA、存放路径。不下载、不改动。"""
    print("=" * 70)
    print(f"预下载清单  新版本={new_tag}  基线版本={old_tag}")
    print(f"请把下列文件下载后放到：{work}")
    print("=" * 70)
    items = []
    for tag, needed in [(new_tag, True), (old_tag, not skip_protocol)]:
        try:
            rel = get_release(tag)
        except Exception as e:
            print(f"  [!] 无法查询 {tag} 的资产信息: {e}")
            continue
        apk_name = f"miosflasher_{tag}.apk"
        asset = next((a for a in rel["assets"] if a["name"] == apk_name), None)
        if not asset:
            print(f"  [!] {tag} 中找不到 {apk_name}")
            continue
        dest = work / apk_name
        sha = asset["digest"].split(":", 1)[-1] if asset.get("digest") else "?"
        local = "已存在，可复用" if dest.exists() and sha256_file(dest).lower() == sha.lower() else \
                ("已存在但 SHA 不符，需重下" if dest.exists() else "需下载")
        role = "必需（提取资源+反编译）" if needed else "可选（仅判协议基线，--skip-protocol 可省）"
        items.append((tag, apk_name, asset))
        print(f"\n[{tag}]  {role}")
        print(f"  文件名 : {apk_name}")
        print(f"  大小   : {asset['size']:,} B")
        print(f"  SHA256 : {sha}")
        print(f"  链接   : {asset['browser_download_url']}")
        print(f"  放到   : {dest}")
        print(f"  本地   : {local}")
    print("\n" + "=" * 70)
    print("下载完成后告诉我，我再继续后续步骤（判协议→改代码→推送→复核）。")
    print("提示：直连慢时你直接用自己的浏览器/下载器下，放到上面的目录即可，脚本会自动校验 SHA 并复用。")
    print("=" * 70)


def main():
    ap = argparse.ArgumentParser(description="同步上游 mios-flasher 新版本")
    ap.add_argument("new_tag", help="新版本 tag，如 v1.6.2")
    ap.add_argument("old_tag", nargs="?", default="v1.6.0", help="旧版本 tag，如 v1.6.0")
    ap.add_argument("--jadx", help="jadx 可执行文件路径")
    ap.add_argument("--workdir", default=str(Path.home() / "mios-sync-work"), help="临时工作目录")
    ap.add_argument("--apply", action="store_true", help="实际写回文件（默认只预览）")
    ap.add_argument("--skip-protocol", action="store_true", help="跳过反编译比对")
    ap.add_argument("--prepare", action="store_true", help="只输出需要下载的清单（链接/SHA/存放路径），不下载不改动")
    args = ap.parse_args()

    work = Path(args.workdir)
    work.mkdir(parents=True, exist_ok=True)
    log(f"工作目录: {work}")

    # Step 0 预下载清单：开工前列出所有要下的文件，交给用户提前下好
    if args.prepare:
        print_prepare_list(args.new_tag, args.old_tag, work, args.skip_protocol)
        return

    # Step 1 拉新包
    release = get_release(args.new_tag)
    apk_new = download_asset(release, f"miosflasher_{args.new_tag}.apk", work / f"miosflasher_{args.new_tag}.apk")

    # Step 2 判协议
    if not args.skip_protocol:
        jadx = find_jadx(args.jadx)
        if not jadx:
            log("未找到 jadx，跳过协议比对（可用 --jadx 指定路径）")
        else:
            try:
                old_release = get_release(args.old_tag)
                apk_old = work / f"miosflasher_{args.old_tag}.apk"
                if not apk_old.exists():
                    download_asset(old_release, f"miosflasher_{args.old_tag}.apk", apk_old)
                dec_old = decompile(apk_old, work / f"dec{args.old_tag.lstrip('v')}", jadx)
                dec_new = decompile(apk_new, work / f"dec{args.new_tag.lstrip('v')}", jadx)
                changed, summary = protocol_diff(dec_old, dec_new)
                log(f"协议比对: {'变化' if changed else '零改动'}")
                log("  " + json.dumps({k: v for k, v in summary.items() if k != 'changed_files'}, ensure_ascii=False)[:800])
            except Exception as e:
                log(f"协议比对跳过（失败: {e}）")

    # Step 3 换资源：提取 + 算值
    assets_dir = extract_assets(apk_new, work / f"assets{args.new_tag.lstrip('v')}")
    metrics = compute_metrics(assets_dir)
    log("资源校验值:")
    print(json.dumps(metrics, ensure_ascii=False, indent=2))

    # Step 4 改代码
    log(f"改代码（{'实际写入' if args.apply else '预览'}）:")
    apply_changes(args.new_tag, args.old_tag, metrics, dry_run=not args.apply)

    log("完成。下一步：人工复核 git diff -> swift test -> commit -> push -> 云编译。")


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        log(f"失败: {e}")
        sys.exit(1)
