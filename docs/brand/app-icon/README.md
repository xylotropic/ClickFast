# ClickFast app icon

The icon packages Floyd’s original C mark from `clickfast-source.png`, using the same crop as `clickfast-mark.svg`, on an opaque white iOS icon canvas. It does not redraw the supplied logo.

`scripts/setup.mjs` copies these resources and writes the phone/iPad icon metadata before its existing signing step. `scripts/apply-app-icon.py APP_PATH` also supports an explicitly coordinated existing build. It does not install or restart anything.

November 16: icon resources are ready. Installation has **not** occurred. Another build modified `.state/derived` during packaging. The last installed runner’s compiled payload is not preserved as a complete signature-valid local baseline. The archive service returned `UnknownCommand` with `SkipUninstall=true`; the installed app remained present. Keep the running build intact. Add the icon during the next coordinated runner deployment and verify the Home Screen plus runner status afterward.
