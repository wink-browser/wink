import SwiftUI

/// A tab as VoiceOver has it, in the sidebar and in the tab strip, as in Safari: one button named by
/// its title, which selects the tab, with what the tab is up to said after the name ("Playing sound"),
/// and closing and muting it (or pausing it, while it's read aloud) among its actions. (Its parts are pictures, and its close button shows
/// only under the pointer: on their own, VoiceOver would read a picture's name and find no way to close it.)
struct TabAccessibility: ViewModifier {
    let tab: Tab
    let isActive: Bool
    let controller: BrowserWindowController

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tab.displayTitle)
            .accessibilityValue(Self.states(of: tab).joined(separator: ", "))
            .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { controller.select(tab) }
            .accessibilityAction(named: "Close Tab") { controller.closeTab(tab) }
            .accessibilityActions {
                if Listening.shared.isReading(tab) {
                    Button(Listening.shared.phase == .paused ? "Resume Listening" : "Pause Listening") { Listening.shared.togglePause() }
                }
                if tab.isPlayingAudio || tab.isAudioMuted {
                    Button(tab.isAudioMuted ? "Unmute Tab" : "Mute Tab") { tab.isAudioMuted.toggle() }
                }
            }
    }

    /// What the tab's marks show, in words, as their tooltips say it.
    @MainActor
    static func states(of tab: Tab) -> [String] {
        var states: [String] = []
        if tab.agentActive {
            states.append("An agent is working here")
        } else if tab.agentOwnerID != nil {
            states.append("Opened by an agent")
        }
        if tab.sharedWithAgents { states.append("Shared with agents") }
        if tab.isCapturingMedia { states.append("Using the camera or microphone") }
        if tab.hasWaitingDialog || tab.hasWaitingCard { states.append("Waiting for an answer") }
        if Listening.shared.isReading(tab) {
            states.append(Listening.shared.phase == .paused ? "Reading aloud, paused" : "Reading aloud")
        }
        if tab.isAudioMuted {
            states.append("Muted")
        } else if tab.isPlayingAudio {
            states.append("Playing sound")
        }
        return states
    }
}

extension View {
    func tabAccessibility(_ tab: Tab, isActive: Bool, controller: BrowserWindowController) -> some View {
        modifier(TabAccessibility(tab: tab, isActive: isActive, controller: controller))
    }
}
