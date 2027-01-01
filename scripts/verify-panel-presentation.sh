#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# Compile the production panel, without launching the app or its sessions.
awk '/^(@MainActor|final class PanelCoordinator)/ {exit} !/^import SimFlutDockCore/' Sources/SimFlutDock/PanelCoordinator.swift > "$scratch/ControlPanel.swift"
awk '/^struct PanelMetrics /,/^}/' Sources/SimFlutDock/ViewSupport.swift >> "$scratch/ControlPanel.swift"
awk '/^struct DeviceMenu:/ {exit} !/^import SimFlutDockCore/' Sources/SimFlutDock/DeviceMenu.swift > "$scratch/DevicePopover.swift"
cp Tests/PanelPresentation/main.swift "$scratch/main.swift"
xcrun swiftc "$scratch/ControlPanel.swift" "$scratch/DevicePopover.swift" "$scratch/main.swift" -o "$scratch/verify"
"$scratch/verify"
