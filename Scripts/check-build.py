"""Verify the unsigned products, including the relationship between all app targets."""
from pathlib import Path
import plistlib
import sys


def require(condition, reason):
    if not condition:
        raise SystemExit(reason)


def read_app(folder):
    with (folder / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    binaries = folder / "MacOS" if folder.name == "Contents" else folder
    require((binaries / info["CFBundleExecutable"]).is_file(), f"缺少可执行文件 {folder.name}")
    return info


base = Path(__file__).resolve().parents[1]
products = base / ".build/App/Build/Products"
mac = products / "Debug/栖集.app/Contents"
phone = products / "Debug-iphonesimulator/StewardPhone.app"
watch = phone / "Watch/WristWatch.app"
apps = {
    "mac": read_app(mac),
    "phone": read_app(phone),
    "phone.share": read_app(phone / "PlugIns/StewardShare.appex"),
    "phone.syncwidget": read_app(phone / "PlugIns/VitaSyncWidget.appex"),
    "phone.watchkitapp": read_app(watch),
    "phone.watchkitapp.dial": read_app(watch / "PlugIns/WristDial.appex"),
}
for member in ("mac", "phone", "phone.share", "phone.syncwidget"):
    expected = "栖集 · 同步" if member == "phone.syncwidget" else "栖集"
    require(apps[member]["CFBundleDisplayName"] == expected, f"应用显示名不匹配 {member}")
prefix = apps["phone"]["CFBundleIdentifier"].removesuffix(".phone")
for suffix, info in apps.items():
    require(info["CFBundleIdentifier"] == f"{prefix}.{suffix}", f"标识不匹配 {suffix}")
    require("$(" not in str(info), f"发现未展开的设置 {suffix}")
    require(info["CFBundleVersion"] == apps["phone"]["CFBundleVersion"], f"版本不匹配 {suffix}")
for member in ["phone", "phone.share", "phone.syncwidget"]:
    require(apps[member]["StewardGroup"] == f"group.{prefix}", f"共享组不匹配 {member}")
for member in ["phone", "phone.share"]:
    for field in ["StewardKey", "StewardDocumentContainer"]:
        require(apps[member][field] == apps["mac"][field], f"传输设置不匹配 {member}")
for member in ["phone", "phone.watchkitapp"]:
    require(apps[member]["WristContainer"] == apps["mac"]["WristContainer"], f"腕记配置不匹配 {member}")
require(apps["phone.watchkitapp"]["WKCompanionAppBundleIdentifier"] == prefix + ".phone", "手表伴侣不匹配")
if not list((base / "Config").glob("Local*.xcconfig")):
    require(prefix == "org.example.stewardsync", "检查默认标识")
    for field in ["StewardKey", "StewardDocumentContainer", "WristContainer", "ReadingContainer", "ReadingHost"]:
        require(not apps["mac"][field], f"默认配置不应包含 {field}")
for source in (base / "SourceTools").rglob("*"):
    if source.suffix in (".mjs", ".py"):
        bundled = mac / "Resources" / source.relative_to(base)
        require(bundled.read_bytes() == source.read_bytes(), f"来源脚本缺失或不同 {source.name}")
models = mac / "Resources/VoiceModels"
require(models.is_dir() == ("--voice-models" in sys.argv), "请清理 .build/App 后按所需模型配置重新构建")
print("六个应用与扩展的嵌入关系、版本、共享配置和 Mac 资源检查通过。")
