import XCTest

@testable import SimFlutDockCore

final class AutomaticPanelBindingTests: XCTestCase {
    func testFocusRequiresOneDeviceAndOneActiveProject() {
        let phone = SimulatorDevice(udid: "SIM-A", name: "Test Phone", state: "Booted")
        let other = SimulatorDevice(udid: "SIM-B", name: phone.name, state: "Booted")
        let first = SessionKey(projectID: UUID(), deviceID: phone.id)
        let second = SessionKey(projectID: UUID(), deviceID: phone.id)
        let elsewhere = SessionKey(projectID: first.projectID, deviceID: other.id)
        XCTAssertEqual(
            AutomaticPanelBinding.session(for: phone.name, devices: [phone], active: [first, elsewhere]), first)
        XCTAssertNil(AutomaticPanelBinding.session(for: phone.name, devices: [phone], active: [first, second]))
        XCTAssertNil(AutomaticPanelBinding.session(for: phone.name, devices: [phone, other], active: [first]))
        XCTAssertNil(AutomaticPanelBinding.session(for: phone.name, devices: [phone], active: [elsewhere]))
    }

    func testAlreadyOpenSimulatorAndRepeatedRefresh() {
        var binding = AutomaticPanelBinding()
        let device = UUID()
        XCTAssertTrue(binding.update(windowIDs: [device], focusedID: nil))
        XCTAssertEqual(binding.windowID, device)
        // A refresh must not undo explicit hiding of the panel.
        XCTAssertFalse(binding.update(windowIDs: [device], focusedID: device))
    }

    func testNewSimulatorReplacesPreviouslyAttachedWindow() {
        var binding = AutomaticPanelBinding()
        let old = UUID()
        let launched = UUID()
        binding.update(windowIDs: [old], focusedID: old)
        XCTAssertTrue(binding.update(windowIDs: [old, launched], focusedID: old))
        XCTAssertEqual(binding.windowID, launched)
    }

    func testManualHideSurvivesWindowDiscoveryAndHostRelaunchUntilExplicitShow() {
        var binding = AutomaticPanelBinding()
        let first = UUID()
        let second = UUID()
        XCTAssertTrue(binding.update(windowIDs: [first], focusedID: first))
        binding.hide()
        XCTAssertFalse(binding.update(windowIDs: [first, second], focusedID: second))
        XCTAssertEqual(binding.windowID, second)
        XCTAssertFalse(binding.update(windowIDs: [], focusedID: nil))
        XCTAssertFalse(binding.update(windowIDs: [first], focusedID: first))
        XCTAssertFalse(binding.isShown)
        binding.show()
        XCTAssertTrue(binding.isShown)
        XCTAssertTrue(binding.update(windowIDs: [first, second], focusedID: second))
    }

    func testMultipleWindowsUseFocusWithoutArbitrarySelection() {
        var binding = AutomaticPanelBinding()
        let first = UUID()
        let second = UUID()
        XCTAssertFalse(binding.update(windowIDs: [first, second], focusedID: nil))
        XCTAssertNil(binding.windowID)
        XCTAssertTrue(binding.update(windowIDs: [first, second], focusedID: second))
        XCTAssertEqual(binding.windowID, second)
        XCTAssertFalse(binding.update(windowIDs: [first, second], focusedID: first))
        XCTAssertEqual(binding.windowID, first)
    }

    func testHostTerminationAndRelaunch() {
        var binding = AutomaticPanelBinding()
        let original = UUID()
        let relaunched = UUID()
        binding.update(windowIDs: [original], focusedID: original)
        XCTAssertFalse(binding.update(windowIDs: [], focusedID: original))
        XCTAssertNil(binding.windowID)
        XCTAssertTrue(binding.update(windowIDs: [relaunched], focusedID: nil))
        XCTAssertEqual(binding.windowID, relaunched)
    }
}
