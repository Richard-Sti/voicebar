#!/bin/bash
set -eu
cd "$(dirname "$0")"
python3 - <<'PY'
import json
from pathlib import Path
from zipfile import ZipFile

version = json.loads(Path("package.json").read_text())["version"]
Path("../macos/build").mkdir(exist_ok=True)
with ZipFile("../macos/build/voicebar.vsix", "w") as archive:
    for name in ("package.json", "extension.js"):
        archive.write(name, "extension/" + name)
    archive.writestr("[Content_Types].xml", """<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
    <Default Extension="json" ContentType="application/json"/>
    <Default Extension="js" ContentType="application/javascript"/>
    <Default Extension="vsixmanifest" ContentType="text/xml"/></Types>""")
    archive.writestr("extension.vsixmanifest", f"""<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
    <Metadata><Identity Language="en-US" Id="voicebar" Version="{version}" Publisher="rstiskalek"/>
    <DisplayName>VoiceBar</DisplayName><Description>Pair a VoiceBar session</Description>
    <Properties><Property Id="Microsoft.VisualStudio.Code.Engine" Value="^1.100.0"/></Properties></Metadata>
    <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
    <Assets><Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/></Assets></PackageManifest>""")
PY
code --install-extension ../macos/build/voicebar.vsix --force
