<div align="center">
  <img src="Resources/AppIcon.png" width="96" alt="SimFlutDock">
  <h1>SimFlutDock</h1>
  <p>Run Flutter projects and switch devices from the macOS menu bar.</p>
  <p><a href="README.md">Русский</a> · <a href="CHANGELOG.md">Changelog</a> · <a href="LICENSE">MIT</a></p>
  <img src="docs/images/projects-dark.png" width="518" alt="Four compact project tiles in dark mode">
</div>

Choose a device and launch mode on the project tile, then click the project icon to run or update the app. Run the same project on multiple devices and switch between them while all your sessions keep running.

## Install

[**Download SimFlutDock 1.1.0 (.dmg)**](https://github.com/Shishani58/Fluttios/releases/download/v1.1.0/SimFlutDock-1.1.0.dmg)

Requires **macOS 14+**, the **Flutter SDK** and full **Xcode**. Supports Apple Silicon and Intel. Open the DMG and drag the app to **Applications**.

The build is not notarized by Apple. If macOS blocks the first launch, follow [Apple’s guidance](https://support.apple.com/en-us/102445).

Check for updates in **Settings → General → App Updates**. Before installing, SimFlutDock verifies the SHA-256 checksum and signature and asks for confirmation before stopping active Flutter sessions.

## Quick start

1. Click the SimFlutDock menu bar icon, choose **Open Project** and select a folder containing `pubspec.yaml`. Use **+** to add another project.
2. Choose a device at the top of the tile. Physical iPhones, iPads and Android devices default to **Profile**. The iOS Simulator supports Debug only.
3. Click the project icon. Hover over it to see **▶** for Run or **↻** for Smart Run in the center. SimFlutDock remembers your mode choice for each project and device. Changing modes during a session takes effect on the next launch.

If the project uses **FVM**, leave SDK selection on Automatic in the project settings.

Click the **project name** below the icon to bring its running app to the front in the iOS Simulator. SimFlutDock can also find apps started from Xcode or Terminal. If several instances are running, select the simulator on the tile.

## Smart Run

In an active Debug session, **↻** always starts with **Hot Reload** to preserve app state. If Flutter rejects the reload or any error occurs, SimFlutDock tries **Hot Restart**, which resets state. Only if that also fails does **Rerun** rebuild and relaunch the app. A full rebuild can also happen when both attempts fail with compilation errors.

Changes to dependencies, the SDK, native files or launch settings follow the same sequence. To apply those changes immediately, choose **Rerun** manually. If no Debug session is available for hot reload, SimFlutDock uses **Run** to start the app or **Rerun** to rebuild and relaunch it.

- To choose Hot Reload, Hot Restart or Rerun manually, click the down arrow at the bottom of the tile or beside **↻** on the floating panel.
- Open **… → Devices** to run on another device or choose **Reload all** to hot reload the project’s eligible Debug sessions together.
- Open **… → Logs** to search errors, jump to Dart source files and copy diagnostic reports. Switching log sessions keeps Run and Stop pointed at the device selected in the panel.

## Menu bar icon

- **Click** to open Projects. The gear opens Settings directly. Click **⏻** next to the gear to quit SimFlutDock. If Flutter sessions are active, SimFlutDock asks for confirmation before stopping them.
- **Right-click** (or use a two-finger click or **Control-click**) to trigger Smart Run for the most recently opened project. It’s the first tile on the left when you open Projects. If there are no saved projects, Projects opens instead.
- **Option-click** to show the floating panel.

## Project tiles and panel

In **Settings → General → Project Tiles**, preview each size, choose a single row or two columns, and show controls either always or on hover. The default is a single row of compact tiles with controls always visible.

<p align="center">
  <img src="docs/images/projects-light.png" width="646" alt="Medium tiles with launch mode labels in light mode">
</p>

Run, Smart Run, Hot Reload, Hot Restart, Rerun and **Reload all** automatically close the project list and hide the floating panel if either is open. The next time you launch SimFlutDock, it uses your saved panel visibility setting.

Click **×** to hide the panel manually. To bring it back, **Option-click** the menu bar icon or choose **Show Panel** in the project menu.

Click **DevTools** to see the selected session and available tools. Choose a tool to open it in your browser. To attach the panel to Simulator or Device Hub, enable SimFlutDock under **System Settings → Privacy & Security → Accessibility**.

<p align="center">
  <img src="docs/images/panel.png" width="344" alt="Floating panel with Smart Run, Stop, Logs and DevTools">
</p>

[Devices and sessions](docs/images/devices.png) · [Tile settings](docs/images/general.png) · [Simulator tools](docs/images/tools.png)

## AI session control (MCP)

AI clients can discover projects and devices, launch with saved settings, read state and logs, use **Hot Reload**, **Hot Restart**, **Rerun**, and **Stop**, open deep links, and take screenshots. Open SimFlutDock, then connect Codex using Python 3.

```bash
codex mcp add fluttios -- python3 /Applications/SimFlutDock.app/Contents/Resources/fluttios-mcp.py
```

Set `tool_timeout_sec = 120` in the Codex server configuration. See [other clients and tool details](docs/mcp.md).

## Build from source

```bash
git clone https://github.com/Shishani58/Fluttios.git
cd Fluttios
APP_OUTPUT=/Applications/SimFlutDock.app ./scripts/build-app.sh
open /Applications/SimFlutDock.app
```

This installs or updates the app in Applications. To build a separate copy in `dist`, run `./scripts/build-app.sh`. To create a DMG, run `./scripts/build-dmg.sh`.

For local checks, source layout and integration tests, see [Contributing](CONTRIBUTING.md).
