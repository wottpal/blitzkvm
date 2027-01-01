# App icon

`AppIcon.icon` is the source of BlitzKVM's icon, "Soft Glow": an amber glass cursor on a glossy dark tile. Open it in Icon Composer to edit it. The PNG inside (1254 × 1254) is the original artwork; `AppIcon.prompt.txt` records how it was generated.

Two settings look odd but are deliberate. The image layer's own glass effect is off, so the artwork stays as drawn. The black fill keeps color from showing through the artwork's transparent margins. macOS adds the mask and padding.

After editing, run `make -C macos icon` from the repository root. It needs only Xcode (`actool`), and every app build runs it. It writes:

- `Support/AppIcon.icns`: the fallback icon in all ten standard sizes. It is committed; don't edit it by hand, and commit it when it changed.
- `build/icon/Assets.car`: the compiled icon with its appearance variants.
- `build/icon/partial-info.plist`: the compiler's keys, for comparison. `CFBundleIconName` and `CFBundleIconFile` in `Info.plist.in` must match them.

The app contains `Assets.car` and `AppIcon.icns`, not the source.

The other files in this folder are described where they are used: `Firmware.json`, `InstallGuard.sh` and `Licenses/` in [Updating and releasing](../../docs/RELEASING.md#firmware), `Info.plist.in` in [Release a version](../../docs/RELEASING.md#release-a-version).
