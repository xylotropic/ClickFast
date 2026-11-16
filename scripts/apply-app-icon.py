#!/usr/bin/env python3
"""Package Floyd's existing ClickFast C mark into an unsigned/generated app host.

Run before the existing codesign step. This never builds, installs or restarts a runner.
"""
import argparse,plistlib,shutil
from pathlib import Path
p=argparse.ArgumentParser();p.add_argument('app',type=Path);a=p.parse_args()
root=Path(__file__).resolve().parents[1];assets=root/'docs/brand/app-icon'
for name in ['AppIcon60x60@2x.png','AppIcon60x60@3x.png','AppIcon76x76.png','AppIcon76x76@2x.png','AppIcon83.5x83.5@2x.png']:
 shutil.copy2(assets/name,a.app/name)
info=a.app/'Info.plist';d=plistlib.loads(info.read_bytes())
d['CFBundleIcons']={'CFBundlePrimaryIcon':{'CFBundleIconFiles':['AppIcon60x60'],'UIPrerenderedIcon':False}}
d['CFBundleIcons~ipad']={'CFBundlePrimaryIcon':{'CFBundleIconFiles':['AppIcon60x60','AppIcon76x76','AppIcon83.5x83.5'],'UIPrerenderedIcon':False}}
info.write_bytes(plistlib.dumps(d,fmt=plistlib.FMT_BINARY))
print('Packaged ClickFast icon; sign and verify this app before installation.')
