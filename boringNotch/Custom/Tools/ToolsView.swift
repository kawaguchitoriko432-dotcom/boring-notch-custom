//
//  ToolsView.swift
//  boringNotch
//
//  Вкладка «Кнопки»: запускает готовые приложения-кнопки Дмитрия
//  («Не засыпать», «Экран не гаснет», «Заблокировать экран», «Переключить F-клавиши», «Сетевой Город»)
//  и подсвечивает активные переключатели по реальному состоянию системы.
//  Шторка ничего не меняет в системе сама: она только открывает эти приложения,
//  поэтому их права и запрос пароля остаются как раньше.
//

import AppKit
import Combine
import IOKit.pwr_mgt
import SwiftUI

private struct ToolButton: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    /// Имя приложения-кнопки (без .app).
    let appName: String
}

private let toolButtons: [ToolButton] = [
    ToolButton(
        id: "awake", title: "Не засыпать", subtitle: "Крышка вкл/выкл",
        symbol: "cup.and.saucer.fill", tint: Color(red: 0.30, green: 0.85, blue: 0.45),
        appName: "Не засыпать"),
    ToolButton(
        id: "display-awake", title: "Экран", subtitle: "Не гасить вкл/выкл",
        symbol: "display", tint: Color(red: 0.55, green: 0.60, blue: 1.00),
        appName: "Экран не гаснет"),
    ToolButton(
        id: "lock", title: "Заблокировать", subtitle: "Экран",
        symbol: "lock.fill", tint: Color(red: 1.00, green: 0.80, blue: 0.20),
        appName: "Заблокировать экран"),
    ToolButton(
        id: "fn", title: "F-клавиши", subtitle: "Переключить режим",
        symbol: "keyboard.fill", tint: Color(red: 0.95, green: 0.50, blue: 0.30),
        appName: "Переключить F-клавиши"),
    ToolButton(
        id: "sgo", title: "Сетевой Город", subtitle: "Туннель вкл/выкл",
        symbol: "graduationcap.fill", tint: Color(red: 0.35, green: 0.75, blue: 1.00),
        appName: "Сетевой Город"),
]

private struct ToolStates: Equatable {
    var sleepDisabled: Bool = false
    var displayAwake: Bool = false
    var displaySleepMinutes: Int = 10
    var fnGameMode: Bool = false
    var sgoTunnelOn: Bool = false
    var loaded: Bool = false

    func isActive(for id: String) -> Bool? {
        guard loaded else { return nil }
        switch id {
        case "awake": return sleepDisabled
        case "display-awake": return displayAwake
        case "fn": return fnGameMode
        case "sgo": return sgoTunnelOn
        default: return nil
        }
    }

    func subtitle(for tool: ToolButton) -> String {
        guard loaded else { return tool.subtitle }
        switch tool.id {
        case "awake":
            return sleepDisabled ? "Включено" : "Выключено"
        case "display-awake":
            return displayAwake ? "Не гаснет" : "Сон \(displaySleepMinutes) мин"
        case "fn":
            return fnGameMode ? "Игровой" : "Системный"
        case "sgo":
            return sgoTunnelOn ? "Туннель ВКЛ" : "Туннель ВЫКЛ"
        default:
            return tool.subtitle
        }
    }
}

private enum ToolStatusReader {
    static func read() -> ToolStates {
        let pm = readPmset()
        let caffeinateAwake = hasCaffeinateDisplayAssertion()
        let fnGame = readFnState()
        let sgoOn = readSgoRoute()
        return ToolStates(
            sleepDisabled: pm.sleepDisabled,
            displayAwake: caffeinateAwake || pm.displaySleepMinutes == 0,
            displaySleepMinutes: pm.displaySleepMinutes > 0 ? pm.displaySleepMinutes : 10,
            fnGameMode: fnGame,
            sgoTunnelOn: sgoOn,
            loaded: true
        )
    }

    private static func readPmset() -> (sleepDisabled: Bool, displaySleepMinutes: Int) {
        let output = runCommand("/usr/bin/pmset", args: ["-g"])
        var sleepDisabled = false
        var displaySleep = 10
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            if parts[0] == "SleepDisabled" {
                sleepDisabled = (parts[1] == "1")
            } else if parts[0] == "displaysleep", let minutes = Int(parts[1]) {
                displaySleep = minutes
            }
        }
        return (sleepDisabled, displaySleep)
    }

    private static func hasCaffeinateDisplayAssertion() -> Bool {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let dict = unmanaged?.takeRetainedValue() as? NSDictionary else {
            return false
        }
        for value in dict.allValues {
            guard let assertions = value as? [[String: Any]] else { continue }
            for item in assertions {
                let proc = item["Process Name"] as? String ?? ""
                let kind = item["AssertType"] as? String ?? ""
                if proc == "caffeinate" && kind == "PreventUserIdleDisplaySleep" {
                    return true
                }
            }
        }
        return false
    }

    private static func readFnState() -> Bool {
        CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        if let val = CFPreferencesCopyAppValue(
            "com.apple.keyboard.fnState" as CFString,
            kCFPreferencesAnyApplication
        ) as? Bool {
            return val
        }
        return false
    }

    private static func readSgoRoute() -> Bool {
        let output = runCommand("/usr/sbin/netstat", args: ["-rn", "-f", "inet"])
        for rawLine in output.split(whereSeparator: \.isNewline) {
            if rawLine.hasPrefix("188.19.122.186 ") || rawLine.hasPrefix("188.19.122.186\t") {
                return true
            }
        }
        return false
    }

    private static func runCommand(_ path: String, args: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// Папки, где ищем приложения-кнопки (по порядку).
private func candidateURLs(for appName: String) -> [URL] {
    let home = LimitsReader.realHome
    return [
        home.appendingPathComponent("Applications/Системные кнопки/\(appName).app"),
        home.appendingPathComponent("Desktop/Системные кнопки/\(appName).app"),
    ]
}

struct ToolsView: View {
    @State private var message: String?
    @State private var pressed: String?
    @State private var states = ToolStates()
    @State private var isRefreshing = false

    private let pollTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                ForEach(toolButtons) { tool in
                    let active = states.isActive(for: tool.id) == true
                    Button { launch(tool) } label: {
                        VStack(spacing: 6) {
                            Image(systemName: tool.symbol)
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(tool.tint)
                            Text(tool.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(states.subtitle(for: tool))
                                .font(.system(size: 10, weight: active ? .medium : .regular))
                                .foregroundStyle(active ? tool.tint : .secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(
                                    active
                                        ? tool.tint.opacity(pressed == tool.id ? 0.34 : 0.22)
                                        : Color.white.opacity(pressed == tool.id ? 0.18 : 0.07)
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(active ? tool.tint.opacity(0.75) : Color.clear, lineWidth: 1.2)
                        )
                        .overlay(alignment: .topTrailing) {
                            if active {
                                Circle()
                                    .fill(tool.tint)
                                    .frame(width: 7, height: 7)
                                    .shadow(color: tool.tint.opacity(0.9), radius: 3)
                                    .padding(8)
                            }
                        }
                        .animation(.easeInOut(duration: 0.2), value: active)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let message {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 4)
        .onAppear { refreshStates() }
        .onReceive(pollTimer) { _ in refreshStates() }
    }

    private func refreshStates() {
        guard !isRefreshing else { return }
        isRefreshing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let fresh = ToolStatusReader.read()
            DispatchQueue.main.async {
                states = fresh
                isRefreshing = false
            }
        }
    }

    private func launch(_ tool: ToolButton) {
        pressed = tool.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { pressed = nil }
        message = nil
        open(candidateURLs(for: tool.appName)[...], tool: tool)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { refreshStates() }
    }

    /// Пробуем кандидатов по очереди; если ни один не открылся, подсказываем, куда положить.
    private func open(_ urls: ArraySlice<URL>, tool: ToolButton) {
        guard let url = urls.first else {
            message = "Не нашёл «\(tool.appName)». Положите папку «Системные кнопки» в ~/Applications."
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if error != nil {
                DispatchQueue.main.async { open(urls.dropFirst(), tool: tool) }
            }
        }
    }
}
