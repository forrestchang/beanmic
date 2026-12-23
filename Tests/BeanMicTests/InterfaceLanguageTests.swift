// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import BeanMic

@Test func languageSelectionIsLocalAndPreservesExistingPreferences() throws {
    let suite = "BeanMicTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(InterfaceLanguage.selected(in: defaults, preferred: ["en-US"]) == .english)
    #expect(InterfaceLanguage.selected(in: defaults, preferred: ["zh-Hans", "en"]) == .chinese)
    defaults.set(true, forKey: "didChooseFollowRole")
    defaults.set(3, forKey: "dictationTrigger")
    #expect(InterfaceLanguage.selected(in: defaults, preferred: ["en-US"]) == .chinese)
    InterfaceLanguage.english.save(in: defaults)
    #expect(InterfaceLanguage.selected(in: defaults, preferred: ["zh-Hans"]) == .english)
    InterfaceLanguage.chinese.save(in: defaults)
    #expect(InterfaceLanguage.selected(in: defaults, preferred: ["en"]) == .chinese)
    #expect(defaults.integer(forKey: "dictationTrigger") == 3)
}

@Test @MainActor func translatesMenuRolesAndLiveDiagnostics() {
    let en = InterfaceLanguage.english
    #expect(en.status(FollowRole.host.label) == "Host · Connect to Recorder")
    #expect(en.status(FollowRole.receiver.label) == "Receiver · Receive over LAN")
    #expect(en.status(InternalTrigger.nine.title) == "⌃ ⇧ 9")
    #expect(en.status("接收端 6 → 主机 · 最近点击") == "Receiver 6 → Host · Last click")
    #expect(en.status("1.3.x · v2 · 兼容") == "1.3.x · v2 · Compatible")
    #expect(en.status("请先开启录音豆") == "Start the recorder first")
    #expect(en.status("BlackHole 2ch") == "BlackHole 2ch")
    #expect(InterfaceLanguage.chinese.status("请先开启录音豆") == "请先开启录音豆")
    #expect(InterfaceLanguage.chinese.text("开始收音", "Start Recording") == "开始收音")
    #expect(en.text("开始收音", "Start Recording") == "Start Recording")
    for mode in ShortcutMode.allCases {
        #expect(en.status(mode.label).range(of: "\\p{Han}", options: .regularExpression) == nil)
    }
}
