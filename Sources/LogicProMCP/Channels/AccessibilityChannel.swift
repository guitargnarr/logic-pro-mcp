import ApplicationServices
import Foundation

/// Channel that reads and mutates Logic Pro state via the macOS Accessibility API.
/// Primary channel for state queries (transport, tracks, mixer) and UI mutations
/// (clicking mute/solo buttons, reading fader values, etc.)
actor AccessibilityChannel: Channel {
    let id: ChannelID = .accessibility

    func start() async throws {
        // Verify AX trust. If not trusted, the process needs to be added to
        // System Preferences > Privacy & Security > Accessibility.
        let trusted = AXIsProcessTrusted()
        guard trusted else {
            throw AccessibilityError.notTrusted
        }
        guard ProcessUtils.isLogicProRunning else {
            Log.warn("Logic Pro not running at AX channel start", subsystem: "ax")
            return
        }
        Log.info("Accessibility channel started", subsystem: "ax")
    }

    func stop() async {
        Log.info("Accessibility channel stopped", subsystem: "ax")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        guard ProcessUtils.isLogicProRunning else {
            return .error("Logic Pro is not running")
        }

        switch operation {
        // MARK: - Transport reads
        case "transport.get_state":
            return getTransportState()

        // MARK: - Transport mutations
        case "transport.toggle_cycle":
            return toggleTransportButton(named: "Cycle")
        case "transport.toggle_metronome":
            return toggleTransportButton(named: "Metronome")
        case "transport.set_tempo":
            return setTempo(params: params)
        case "transport.set_cycle_range":
            return setCycleRange(params: params)
        case "nav.goto_bar", "transport.goto_position":
            return gotoBar(params: params)

        // MARK: - Track reads
        case "track.get_tracks":
            return getTracks()
        case "track.get_selected":
            return getSelectedTrack()

        // MARK: - Track mutations
        case "track.select":
            return selectTrack(params: params)
        case "track.set_mute":
            return setTrackToggle(params: params, button: "Mute")
        case "track.set_solo":
            return setTrackToggle(params: params, button: "Solo")
        case "track.set_arm":
            return setTrackToggle(params: params, button: "Record")
        case "track.rename":
            return renameTrack(params: params)
        case "track.set_color":
            return .error("Track color setting not supported via AX")

        // MARK: - Mixer reads
        case "mixer.get_state":
            return getMixerState()
        case "mixer.get_channel_strip":
            return getChannelStrip(params: params)

        // MARK: - Mixer mutations
        case "mixer.set_volume":
            return setMixerValue(params: params, target: .volume)
        case "mixer.set_pan":
            return setMixerValue(params: params, target: .pan)
        case "mixer.set_send":
            return .error("Send adjustment not yet implemented via AX")
        case "mixer.set_input", "mixer.set_output":
            return .error("I/O routing not yet implemented via AX")
        case "mixer.toggle_eq":
            return .error("EQ toggle not yet implemented via AX")
        case "mixer.reset_strip":
            return .error("Strip reset not yet implemented via AX")

        // MARK: - Navigation
        case "nav.get_markers":
            return .error("Marker reading not yet implemented via AX")
        case "nav.rename_marker":
            return .error("Marker renaming not yet implemented via AX")

        // MARK: - Project
        case "project.get_info":
            return getProjectInfo()

        // MARK: - Regions
        case "region.get_regions":
            return .error("Region reading not yet implemented via AX")
        case "region.select", "region.loop", "region.set_name", "region.move", "region.resize":
            return .error("Region operations not yet implemented via AX")

        // MARK: - Plugins
        case "plugin.list", "plugin.insert", "plugin.bypass", "plugin.remove":
            return .error("Plugin operations not yet implemented via AX")

        // MARK: - Automation
        case "automation.get_mode":
            return .error("Automation mode reading not yet implemented via AX")
        case "automation.set_mode":
            return .error("Automation mode setting not yet implemented via AX")

        default:
            return .error("Unsupported AX operation: \(operation)")
        }
    }

    func healthCheck() async -> ChannelHealth {
        guard AXIsProcessTrusted() else {
            return .unavailable("Accessibility not trusted — add this process in System Preferences")
        }
        guard ProcessUtils.isLogicProRunning else {
            return .unavailable("Logic Pro is not running")
        }
        // Quick smoke test: can we reach the app root?
        guard AXLogicProElements.appRoot() != nil else {
            return .unavailable("Cannot access Logic Pro AX element")
        }
        return .healthy(detail: "AX connected to Logic Pro")
    }

    // MARK: - Transport

    private func getTransportState() -> ChannelResult {
        guard let transport = AXLogicProElements.getTransportBar() else {
            return .error("Cannot locate transport bar")
        }
        let state = AXValueExtractors.extractTransportState(from: transport)
        return encodeResult(state)
    }

    private func toggleTransportButton(named name: String) -> ChannelResult {
        guard let button = AXLogicProElements.findTransportButton(named: name) else {
            return .error("Cannot find transport button: \(name)")
        }
        guard AXHelpers.performAction(button, kAXPressAction) else {
            return .error("Failed to press transport button: \(name)")
        }
        return .success("{\"toggled\":\"\(name)\"}")
    }

    private func setTempo(params: [String: String]) -> ChannelResult {
        guard let tempoStr = params["tempo"], let _ = Double(tempoStr) else {
            return .error("Missing or invalid 'tempo' parameter")
        }
        guard let transport = AXLogicProElements.getTransportBar() else {
            return .error("Cannot locate transport bar")
        }
        // Find the tempo text field and set its value
        let texts = AXHelpers.findAllDescendants(of: transport, role: kAXTextFieldRole, maxDepth: 4)
        for field in texts {
            let desc = AXHelpers.getDescription(field)?.lowercased() ?? ""
            if desc.contains("tempo") || desc.contains("bpm") {
                AXHelpers.setAttribute(field, kAXValueAttribute, tempoStr as CFTypeRef)
                AXHelpers.performAction(field, kAXConfirmAction)
                return .success("{\"tempo\":\(tempoStr)}")
            }
        }
        return .error("Cannot locate tempo field")
    }

    /// Locate by writing the LCD's position sliders (Logic Pro 12: AXSlider "bar"/"beat"/"division"/"tick").
    private func gotoBar(params: [String: String]) -> ChannelResult {
        // transport.goto_position arrives as {position: "BAR.1.1.1"} (TransportDispatcher), nav.goto_bar as {bar}: read
        // either. Before 2026-12-13 a position was refused here and the router fell to the CGEvent key (47 is the
        // period key, Logic's one-bar forward), so every locate moved the playhead one bar and reported success.
        let barStr = params["bar"] ?? params["position"]?.split(separator: ".").first.map(String.init)
        guard let barStr, let bar = Int(barStr), bar >= 1 else {
            return .error("Missing or invalid 'bar' parameter")
        }
        // Logic 12's playhead fields: window > AXToolbar "Control Bar" > group > "Transport Display" > "Playhead Position" >
        // AXSlider bar/beat/division/tick (read 2026-12-13). getTransportBar() answers another group with no sliders, and
        // the cycle locators carry bar/beat fields of their own, so the playhead's own group is the one written.
        guard let window = AXLogicProElements.mainWindow(),
              let playhead = AXHelpers.findDescendant(of: window, role: kAXGroupRole, description: "Playhead Position", maxDepth: 6)
        else {
            return .error("Cannot locate the LCD's Playhead Position (is the Custom LCD on the control bar?)")
        }
        let sliders = AXHelpers.findAllDescendants(of: playhead, role: kAXSliderRole, maxDepth: 2)
        var wrote = false
        let wanted: [String: Int] = ["bar": bar, "beat": 1, "division": 1, "tick": 1]
        // Logic moves an LCD field one unit toward the written value per write (2026-12-13: at bar 3, writing 1 read 2,
        // writing 1 again read 1), so write until the field reads the target.
        var reached = false
        for slider in sliders {
            let desc = AXHelpers.getDescription(slider)?.lowercased() ?? ""
            guard let v = wanted[desc] else { continue }
            var ok = false
            for _ in 0..<900 {
                if let cur = (AXHelpers.getValue(slider) as? NSNumber)?.intValue, cur == v { ok = true; break }
                guard AXHelpers.setAttribute(slider, kAXValueAttribute, NSNumber(value: Double(v))) else { break }
                usleep(20_000)
            }
            if desc == "bar" { wrote = true; reached = ok }
        }
        if !wrote { return .error("Cannot locate the bar slider") }
        return reached ? .success("{\"bar\":\(bar)}") : .error("The playhead did not reach bar \(bar)")
    }

    private func setCycleRange(params: [String: String]) -> ChannelResult {
        // Cycle range setting via AX is fragile — requires locating the cycle locators
        guard let _ = params["start"], let _ = params["end"] else {
            return .error("Missing 'start' and/or 'end' parameters")
        }
        return .error("Cycle range setting not yet fully implemented via AX")
    }

    // MARK: - Tracks

    private func getTracks() -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders()
        if headers.isEmpty {
            return .error("No track headers found — is a project open?")
        }
        var tracks: [TrackState] = []
        for (index, header) in headers.enumerated() {
            let track = AXValueExtractors.extractTrackState(from: header, index: index)
            tracks.append(track)
        }
        return encodeResult(tracks)
    }

    private func getSelectedTrack() -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders()
        for (index, header) in headers.enumerated() {
            if AXValueExtractors.extractSelectedState(header) == true {
                let track = AXValueExtractors.extractTrackState(from: header, index: index)
                return encodeResult(track)
            }
        }
        return .error("No track is currently selected")
    }

    private func selectTrack(params: [String: String]) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let header = AXLogicProElements.findTrackHeader(at: index) else {
            return .error("Track at index \(index) not found")
        }
        guard AXHelpers.performAction(header, kAXPressAction) else {
            return .error("Failed to select track \(index)")
        }
        return .success("{\"selected\":\(index)}")
    }

    private func setTrackToggle(params: [String: String], button buttonName: String) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        let finder: (Int) -> AXUIElement? = switch buttonName {
        case "Mute": AXLogicProElements.findTrackMuteButton
        case "Solo": AXLogicProElements.findTrackSoloButton
        case "Record": AXLogicProElements.findTrackArmButton
        default: { _ in nil }
        }
        guard let button = finder(index) else {
            return .error("Cannot find \(buttonName) button on track \(index)")
        }
        guard AXHelpers.performAction(button, kAXPressAction) else {
            return .error("Failed to click \(buttonName) on track \(index)")
        }
        return .success("{\"track\":\(index),\"toggled\":\"\(buttonName)\"}")
    }

    /// Write text into a Logic label that is read-only via AX.
    ///
    /// Logic's inline labels (track names, and by inspection marker and region
    /// names) expose their text in `AXDescription` and refuse writes to
    /// `AXValue`. Double-clicking one spawns a SEPARATE editor `AXTextField`
    /// which takes application focus and *is* settable — that overlay is the
    /// real write target.
    ///
    /// Use this for any Logic inline-label edit rather than reimplementing it:
    /// every step here exists because the naive version silently did nothing.
    ///
    /// - Parameters:
    ///   - field: the read-only label element (not the editor)
    ///   - newValue: text to write
    ///   - label: human name for the target, used in error messages
    ///   - reFind: re-locates the label for verification, since element
    ///     references go stale across an edit session
    private func editInlineLabel(
        field: AXUIElement,
        newValue: String,
        label: String,
        reFind: () -> AXUIElement?
    ) -> ChannelResult {
        guard let frame = AXHelpers.getFrame(field), frame.width > 0, frame.height > 0 else {
            return .error("Cannot read a usable frame for \(label)")
        }
        // A synthesized click needs a real on-screen target; off-screen rows
        // still report valid frames.
        let screen = CGDisplayBounds(CGMainDisplayID())
        guard frame.midY > 0, frame.midY < screen.height,
              frame.midX > 0, frame.midX < screen.width else {
            return .error(
                "\(label) is off-screen (x=\(Int(frame.midX)), y=\(Int(frame.midY))). "
                + "Scroll it into view first."
            )
        }
        guard let pid = ProcessUtils.logicProPID() else {
            return .error("Logic Pro is not running")
        }
        let appElement = AXHelpers.axApp(pid: pid)
        let original = AXHelpers.getDescription(field)

        AXHelpers.doubleClick(at: CGPoint(x: frame.midX, y: frame.midY))

        // Poll for the editor overlay to take focus (~1s).
        var editor: AXUIElement?
        for _ in 0..<20 {
            usleep(50_000)
            guard let focused = AXHelpers.focusedElement(ofApp: appElement) else { continue }
            if AXHelpers.getRole(focused) == kAXTextFieldRole,
               AXHelpers.isSettable(focused, kAXValueAttribute) {
                editor = focused
                break
            }
        }
        guard let editor else {
            return .error(
                "Edit mode did not open for \(label) — no settable text field took "
                + "focus after double-click"
            )
        }
        guard AXHelpers.setAttribute(editor, kAXValueAttribute, newValue as CFTypeRef) else {
            AXHelpers.performAction(editor, kAXCancelAction)
            return .error("Could not write into the editor for \(label)")
        }
        AXHelpers.performAction(editor, kAXConfirmAction)
        usleep(200_000)

        // Never report success unverified.
        let actual = AXHelpers.getDescription(reFind() ?? field)
        guard actual == newValue else {
            return .error(
                "Edit of \(label) did not take — reads "
                + "\(actual.map { "\"\($0)\"" } ?? "nil")"
                + (original.map { ", was \"\($0)\"" } ?? "")
            )
        }
        return .success("")
    }

    private func renameTrack(params: [String: String]) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr),
              let name = params["name"] else {
            return .error("Missing 'index' or 'name' parameter")
        }
        guard let field = AXLogicProElements.findTrackNameField(trackIndex: index) else {
            return .error("Cannot find name field for track \(index)")
        }
        let result = editInlineLabel(
            field: field,
            newValue: name,
            label: "track \(index) name",
            reFind: { AXLogicProElements.findTrackNameField(trackIndex: index) }
        )
        guard result.isSuccess else { return result }
        return .success("{\"track\":\(index),\"name\":\"\(name)\"}")
    }

    // MARK: - Mixer

    private enum MixerTarget {
        case volume
        case pan
    }

    private func getMixerState() -> ChannelResult {
        guard let mixer = AXLogicProElements.getMixerArea() else {
            return .error("Cannot locate mixer — is it visible?")
        }
        let strips = AXHelpers.getChildren(mixer)
        var channelStrips: [ChannelStripState] = []

        for (index, strip) in strips.enumerated() {
            let sliders = AXHelpers.findAllDescendants(of: strip, role: kAXSliderRole, maxDepth: 4)
            let volume = sliders.first.flatMap { AXValueExtractors.extractSliderValue($0) } ?? 0.0
            let pan = sliders.count > 1
                ? AXValueExtractors.extractSliderValue(sliders[1]) ?? 0.0
                : 0.0

            channelStrips.append(ChannelStripState(
                trackIndex: index,
                volume: volume,
                pan: pan
            ))
        }
        return encodeResult(channelStrips)
    }

    private func getChannelStrip(params: [String: String]) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let mixer = AXLogicProElements.getMixerArea() else {
            return .error("Cannot locate mixer — is it visible?")
        }
        let strips = AXHelpers.getChildren(mixer)
        guard index >= 0 && index < strips.count else {
            return .error("Channel strip index \(index) out of range")
        }
        let strip = strips[index]
        let sliders = AXHelpers.findAllDescendants(of: strip, role: kAXSliderRole, maxDepth: 4)
        let volume = sliders.first.flatMap { AXValueExtractors.extractSliderValue($0) } ?? 0.0
        let pan = sliders.count > 1
            ? AXValueExtractors.extractSliderValue(sliders[1]) ?? 0.0
            : 0.0

        let state = ChannelStripState(trackIndex: index, volume: volume, pan: pan)
        return encodeResult(state)
    }

    private func setMixerValue(params: [String: String], target: MixerTarget) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr),
              let valueStr = params["value"], let value = Double(valueStr) else {
            return .error("Missing 'index' or 'value' parameter")
        }
        let element: AXUIElement?
        switch target {
        case .volume:
            element = AXLogicProElements.findFader(trackIndex: index)
        case .pan:
            element = AXLogicProElements.findPanKnob(trackIndex: index)
        }
        guard let slider = element else {
            return .error("Cannot find \(target) control for track \(index)")
        }
        AXHelpers.setAttribute(slider, kAXValueAttribute, NSNumber(value: value))
        let label = target == .volume ? "volume" : "pan"
        return .success("{\"\(label)\":\(value),\"track\":\(index)}")
    }

    // MARK: - Project

    private func getProjectInfo() -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow() else {
            return .error("Cannot locate Logic Pro main window")
        }
        let title = AXHelpers.getTitle(window) ?? "Unknown"
        var info = ProjectInfo()
        info.name = title
        info.lastUpdated = Date()
        return encodeResult(info)
    }

    // MARK: - JSON encoding

    private func encodeResult<T: Encodable>(_ value: T) -> ChannelResult {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(value)
            guard let json = String(data: data, encoding: .utf8) else {
                return .error("Failed to encode result to UTF-8")
            }
            return .success(json)
        } catch {
            return .error("JSON encoding failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Errors

enum AccessibilityError: Error, CustomStringConvertible {
    case notTrusted

    var description: String {
        switch self {
        case .notTrusted:
            return "Process is not trusted for Accessibility. Add it in System Preferences > Privacy & Security > Accessibility."
        }
    }
}
