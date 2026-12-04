import AppKit
import ApplicationServices
import OSLog
import SwiftUI

private let incyID = "llc.itdev.incy"
private let vpnLog = Logger(subsystem: "local.incy-menu.status", category: "VPN")

private func runningINCY() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: incyID).first { !$0.isTerminated }
}

private func incyLaunchConfiguration(showWindow: Bool) -> NSWorkspace.OpenConfiguration {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = showWindow
    configuration.hides = !showWindow
    configuration.addsToRecentItems = showWindow
    configuration.promptsUserIfNeeded = showWindow
    return configuration
}

private func openINCY(showWindow: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
    let workspace = NSWorkspace.shared
    guard let url = workspace.urlForApplication(withBundleIdentifier: incyID) else {
        completion(.failure(BridgeError("macOS не нашла установленное приложение INCY.")))
        return
    }
    workspace.openApplication(at: url, configuration: incyLaunchConfiguration(showWindow: showWindow)) { app, error in
        guard app != nil else {
            completion(.failure(BridgeError("Не удалось запустить INCY. \(error?.localizedDescription ?? "")")))
            return
        }
        completion(.success(()))
    }
}

enum TunnelState: String {
    case connected = "Подключён"
    case disconnected = "Отключён"
    case changing = "Переключается…"
    case unknown = "Статус недоступен"

    init(output: String) {
        switch output.split(whereSeparator: \.isNewline).first?.lowercased() {
        case "connected": self = .connected
        case "disconnected": self = .disconnected
        case "connecting", "disconnecting": self = .changing
        default: self = .unknown
        }
    }

    var symbol: String {
        switch self {
        case .connected: return "checkmark.shield.fill"
        case .disconnected: return "shield"
        case .changing: return "shield.lefthalf.filled"
        case .unknown: return "exclamationmark.shield"
        }
    }

    var toggleTitle: String {
        switch self {
        case .connected: return "Отключить VPN"
        case .disconnected: return "Включить VPN"
        case .changing: return "VPN переключается"
        case .unknown: return "Переключить VPN"
        }
    }
}

struct BridgeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

final class Tunnel {
    private var serviceID: String?

    private func run(_ args: String...) throws -> (Int32, String) {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        task.arguments = ["--nc"] + args
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        try task.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    private func profile() throws -> String {
        if let serviceID { return serviceID }
        let (_, output) = try run("list")
        let matches = output.split(whereSeparator: \.isNewline).filter {
            $0.hasPrefix("*") && $0.contains("[VPN:\(incyID)]")
        }
        let ids = matches.compactMap { line in
            line.split(whereSeparator: \.isWhitespace).first { UUID(uuidString: String($0)) != nil }
                .map(String.init)
        }
        guard ids.count == 1, let id = ids.first else {
            throw BridgeError("Нужен один активный VPN-профиль INCY в настройках macOS.")
        }
        serviceID = id
        return id
    }

    func status() -> TunnelState {
        guard let id = try? profile(), let (code, output) = try? run("status", id), code == 0 else {
            serviceID = nil
            return .unknown
        }
        return TunnelState(output: output)
    }

    func stop() throws {
        let (code, _) = try run("stop", try profile())
        guard code == 0 else { throw BridgeError("macOS отклонила отключение профиля INCY.") }
    }

    func wait(for target: TunnelState) throws -> TunnelState {
        let attempts = target == .connected ? 40 : 18
        for _ in 0..<attempts {
            let current = status()
            if current == target { return current }
            Thread.sleep(forTimeInterval: 0.4)
        }
        throw BridgeError("macOS пока не подтвердила переключение VPN.")
    }
}

enum IncyAction: String, CaseIterable, Identifiable {
    case toggle, refresh, ping, check
    static let toolbar: [Self] = [.refresh, .ping, .check]
    var id: String { rawValue }
    var toolbarTitle: String {
        switch self {
        case .refresh: return "Обновить"
        case .ping: return "Пинг"
        default: return title
        }
    }
    var title: String {
        switch self {
        case .toggle: return "Включение / выключение VPN"
        case .refresh: return "Обновить подписку"
        case .ping: return "Пинг серверов"
        case .check: return "Проверить VPN"
        }
    }
    var symbol: String {
        switch self {
        case .toggle: return "power"
        case .refresh: return "arrow.clockwise"
        case .ping: return "bolt"
        case .check: return "waveform.path.ecg"
        }
    }
    func matchesControl(role: String, identifier: String) -> Bool {
        guard role == "AXButton" else { return false }
        switch self {
        case .toggle: return identifier == "shield"
        case .ping: return identifier == "bolt.fill"
        case .refresh, .check: return false
        }
    }
    var labels: Set<String> {
        switch self {
        case .toggle: return ["подключить", "отключить", "подключить vpn", "отключить vpn",
                               "включить vpn", "выключить vpn", "connect", "disconnect",
                               "connect vpn", "disconnect vpn", "toggle vpn"]
        case .refresh: return ["обновить подписку", "обновить провайдера", "update subscription",
                                "refresh subscription", "refresh provider", "обновить", "refresh"]
        case .ping: return ["пинг", "пинг серверов", "проверить пинг", "проверить задержку",
                             "измерить пинг", "ping all", "ping servers", "test latency", "ping"]
        case .check: return ["проверить", "проверить подключение", "проверить соединение",
                              "проверить vpn", "check connection", "test connection", "check"]
        }
    }
}

struct ServerRow: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let flag: String?
    let latency: Double?

    var displayName: String {
        serverDisplayName(name, flag: flag)
    }
}

private func normalize(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}

private func serverFlag(in labels: [String]) -> String? {
    for label in labels {
        guard let first = label.first(where: { !$0.isWhitespace }) else { continue }
        let scalars = first.unicodeScalars
        let regionalIndicators = scalars.count == 2 && scalars.allSatisfy { (0x1F1E6...0x1F1FF).contains($0.value) }
        let subdivision = scalars.count > 2 && scalars.first?.value == 0x1F3F4 &&
            scalars.last?.value == 0xE007F && scalars.dropFirst().dropLast().allSatisfy {
                (0xE0020...0xE007E).contains($0.value)
            }
        if regionalIndicators || subdivision { return String(first) }
    }
    return nil
}

private func serverDisplayName(_ name: String, flag: String?) -> String {
    guard let flag, name.first.map(String.init) == flag else { return name }
    let title = name.dropFirst().drop(while: { $0.isWhitespace || $0 == "," })
    return title.isEmpty ? name : String(title)
}

private func activeServerID(in rows: [ServerRow], matching labels: [String]) -> String? {
    func key(_ name: String) -> String {
        normalize(name).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    for label in labels {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let flag = serverFlag(in: [trimmed])
        let name = key(serverDisplayName(trimmed, flag: flag))
        guard !name.isEmpty else { continue }
        let matches = rows.filter { (flag == nil || $0.flag == flag) && key($0.displayName) == name }
        if matches.count == 1 { return matches.first?.id }
    }
    return nil
}

private func latency(_ text: String) -> Double? {
    guard let range = text.range(of: #"(?i)\b[0-9]+(?:[.,][0-9]+)?\s*(?:ms|мс)\b"#,
                                 options: .regularExpression),
          let digits = text[range].range(of: #"[0-9]+(?:[.,][0-9]+)?"#, options: .regularExpression)
    else { return nil }
    return Double(text[digits].replacingOccurrences(of: ",", with: "."))
}

private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

private func axString(_ element: AXUIElement, _ key: String) -> String {
    (attribute(element, key) as? String) ?? ""
}

private func axElement(_ element: AXUIElement, _ key: String) -> AXUIElement? {
    guard let value = attribute(element, key),
          CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

private func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    (attribute(element, "AXChildren") as? [AXUIElement]) ?? []
}

private func isVPNMenuCommand(_ action: IncyAction, role: String, identifier: String, title: String) -> Bool {
    guard role == "AXMenuItem" else { return false }
    let names: Set<String>
    switch action {
    case .toggle: names = ["подключить/отключить", "connect/disconnect"]
    case .refresh: names = ["обновить_провайдеры", "обновить провайдеры", "refresh providers", "update providers"]
    case .ping: names = ["тест_задержки", "тест задержки", "latency test", "test latency"]
    case .check: return false
    }
    return names.contains(normalize(identifier)) || names.contains(normalize(title))
}

private func pressable(_ element: AXUIElement) -> Bool {
    var actions: CFArray?
    return AXUIElementCopyActionNames(element, &actions) == .success &&
        ((actions as? [String])?.contains("AXPress") == true)
}

private struct AXNode {
    let element: AXUIElement
    let path: String
    let role: String
    let identifier: String
    let strings: [String]
    var end: Int
}

private struct Binding: Codable {
    let path: String
    let role: String
    let identifier: String
    let labels: [String]
    let parentRoles: [String]
}

final class IncyBridge {
    private var elements: [String: (name: String, element: AXUIElement)] = [:]
    private let defaults = UserDefaults.standard
    private let rowRoles: Set<String> = ["AXButton", "AXRadioButton", "AXRow", "AXCell",
                                         "AXLink", "AXGroup", "AXCheckBox"]
    private let ignoredNames: Set<String> = [
        "incy", "настройки", "settings", "серверы", "servers", "подключение", "connection",
        "текущий провайдер", "current provider", "поддержка", "support", "проверить", "check",
        "память туннеля", "трафик", "норма", "подключено", "отключено"
    ]
    private let protocols: Set<String> = [
        "json", "tcp", "udp", "ws", "tls", "reality", "vless", "vmess", "trojan", "ss",
        "shadowsocks", "wireguard", "hysteria2", "grpc", "quic", "прямой", "direct"
    ]

    private func appRoot() throws -> AXUIElement {
        guard AXIsProcessTrusted() else {
            throw BridgeError("Для списка и кнопок разреши «Универсальный доступ» для IncyMenu.")
        }
        guard let app = runningINCY() else {
            throw BridgeError("INCY завершён. Выбери сервер или нажми «Обновить», чтобы запустить его в фоне.")
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        return root
    }

    func hasWindow() -> Bool {
        guard let root = try? appRoot() else { return false }
        return (attribute(root, "AXWindows") as? [AXUIElement])?.isEmpty == false
    }

    private func snapshot() throws -> [AXNode] {
        let root = try appRoot()
        let windows = (attribute(root, "AXWindows") as? [AXUIElement]) ?? []
        guard !windows.isEmpty else {
            throw BridgeError("У INCY нет доступного окна. Открой «Подключение» и скрой приложение через ⌘H.")
        }
        var nodes: [AXNode] = []
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        func visit(_ element: AXUIElement, path: String, depth: Int) {
            guard depth <= 24, nodes.count < 2400, ProcessInfo.processInfo.systemUptime < deadline else {
                return
            }
            let role = axString(element, "AXRole")
            let identifier = axString(element, "AXIdentifier")
            let keys = role == "AXStaticText"
                ? ["AXValue", "AXTitle", "AXDescription"]
                : ["AXTitle", "AXDescription", "AXHelp", "AXValue"]
            var strings: [String] = []
            for key in keys {
                let value = axString(element, key).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty && !strings.contains(value) { strings.append(value) }
            }
            let index = nodes.count
            nodes.append(AXNode(element: element, path: path, role: role, identifier: identifier,
                                strings: strings, end: index + 1))
            var children = axChildren(element)
            if children.isEmpty && (role == "AXList" || role == "AXTable" || role == "AXOutline") {
                children = (attribute(element, "AXRows") as? [AXUIElement]) ?? []
            }
            for (offset, child) in children.enumerated() {
                visit(child, path: "\(path)/\(offset)", depth: depth + 1)
            }
            nodes[index].end = nodes.count
        }
        for (index, window) in windows.enumerated() {
            visit(window, path: String(index), depth: 0)
        }
        return nodes
    }

    private func isName(_ value: String) -> Bool {
        let text = normalize(value)
        return text.count >= 2 && text.count <= 120 && text.contains(where: \.isLetter) &&
            !text.contains("://") && !ignoredNames.contains(text) && !protocols.contains(text) &&
            latency(text) == nil
    }

    private func parts(_ strings: [String]) -> [String] {
        strings.flatMap { value in
            value.components(separatedBy: .newlines).flatMap {
                $0.components(separatedBy: ", ")
            }.map { text in
                text.replacingOccurrences(
                    of: #"(?i)\s*[,·]?\s*[0-9]+(?:[.,][0-9]+)?\s*(?:ms|мс)\b.*$"#,
                    with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private struct Candidate {
        let node: AXNode
        let name: String
        let flag: String?
        let delay: Double?
        let marked: Bool
        var container: String { String(node.path.prefix(whileDroppingLastComponent: "/")) }
    }

    func servers(waitForControls: Bool = false) throws -> (rows: [ServerRow], liveCheck: Double?, activeID: String?) {
        try waitForINCY(waitForControls) { try readServerRows() }
    }

    private func readServerRows() throws -> (rows: [ServerRow], liveCheck: Double?, activeID: String?) {
        let nodes = try snapshot()
        elements.removeAll(keepingCapacity: true)
        var candidates: [Candidate] = []
        for (index, node) in nodes.enumerated() where rowRoles.contains(node.role) {
            guard node.end - index <= 36 else { continue }
            let descendants = nodes[(index + 1)..<node.end]
            let text = node.strings + descendants.flatMap(\.strings)
            let normalized = text.map(normalize)
            let delay = text.compactMap(latency).first
            let protocolMarker = normalized.contains { protocols.contains($0) } ||
                normalized.contains { $0.range(of: #"\b(vless|vmess|trojan|reality|wireguard|hysteria2|json)\b"#,
                                                options: .regularExpression) != nil }
            let inList = nodes[..<index].reversed().first {
                node.path.hasPrefix($0.path + "/") && ["AXList", "AXTable", "AXOutline"].contains($0.role)
            } != nil
            guard delay != nil || protocolMarker || inList else { continue }
            guard !normalized.contains(where: {
                ignoredNames.contains($0) || ["проверить vpn", "проверить подключение", "check connection"].contains($0)
            }) else { continue }
            guard let name = parts(text).first(where: isName), pressable(node.element) else { continue }
            candidates.append(Candidate(node: node, name: name, flag: serverFlag(in: text),
                                        delay: delay, marked: protocolMarker))
        }
        let credibleContainers = Set(candidates.filter { $0.delay != nil || $0.marked }.map(\.container))
        var rows: [ServerRow] = []
        for item in candidates where item.delay != nil || item.marked || credibleContainers.contains(item.container) {
            // SwiftUI can expose both a row and a nested button for the same server.
            if let last = rows.last, item.node.path.hasPrefix(last.id + "/"), last.name == item.name { continue }
            let row = ServerRow(id: item.node.path, name: item.name, flag: item.flag,
                                latency: item.delay)
            rows.append(row)
            elements[row.id] = (row.name, item.node.element)
        }
        guard !rows.isEmpty else {
            throw BridgeError("INCY не передал строки серверов. Оставь экран «Подключение» с раскрытым провайдером и скрой окно через ⌘H.")
        }
        var result: Double?
        if let index = nodes.firstIndex(where: { $0.strings.map(normalize).contains("проверить") ||
                                                  $0.strings.map(normalize).contains("check connection") }) {
            let path = nodes[index].path
            let group = String(path.prefix(whileDroppingLastComponent: "/"))
            if !group.isEmpty {
                result = nodes[index...].prefix(while: { $0.path.hasPrefix(group + "/") })
                    .prefix(12).flatMap(\.strings).compactMap(latency).first
            }
        }
        return (rows, result, activeServerID(in: rows, matching: activeServerLabels(in: nodes)))
    }

    private func activeServerLabels(in nodes: [AXNode]) -> [String] {
        func nextLabel(after node: AXNode) -> [String] {
            guard nodes.indices.contains(node.end) else { return [] }
            let next = nodes[node.end]
            guard next.role == "AXStaticText",
                  node.path.prefix(whileDroppingLastComponent: "/") == next.path.prefix(whileDroppingLastComponent: "/")
            else { return [] }
            return next.strings
        }

        let statusNames: Set<String> = ["подключено", "connected"]
        let statusLabels = nodes.filter { node in
            node.role == "AXStaticText" && node.strings.map(normalize).contains(where: statusNames.contains)
        }.flatMap(nextLabel)
        let shieldLabels = nodes.filter { IncyAction.toggle.matchesControl(role: $0.role, identifier: $0.identifier) }
            .flatMap(nextLabel)
        return statusLabels + shieldLabels
    }

    func select(_ row: ServerRow, saved: Bool, waitForControls: Bool) throws {
        // Re-read before acting so a subscription reorder cannot select a different server.
        let current = try servers(waitForControls: waitForControls).rows
        let matches = current.filter { candidate in
            candidate.name == row.name && candidate.flag == row.flag && (saved || candidate.id == row.id)
        }
        guard matches.count == 1, let match = matches.first, let entry = elements[match.id] else {
            throw BridgeError("Не удалось однозначно выбрать сервер. Обнови список и выбери его ещё раз.")
        }
        try press(entry.element)
    }

    func action(_ action: IncyAction, waitForControls: Bool) throws {
        let control = try waitForINCY(waitForControls) {
            do {
                return try actionControl(action)
            } catch {
                if let root = try? appRoot(), let command = vpnMenuCommand(action, in: root) { return command }
                throw error
            }
        }
        try press(control)
    }

    private func waitForINCY<T>(_ wait: Bool, operation: () throws -> T) throws -> T {
        let deadline = ProcessInfo.processInfo.systemUptime + (wait ? 8 : 0)
        while true {
            do { return try operation() }
            catch {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
    }

    func startVPN(waitForControls: Bool, whileDisconnected: () -> Bool) throws {
        let root = try appRoot()
        let deadline = ProcessInfo.processInfo.systemUptime + (waitForControls ? 8 : 0)
        var canUseMenu = true
        while true {
            if canUseMenu, let command = vpnMenuCommand(.toggle, in: root) {
                guard whileDisconnected() else { return }
                let result = AXUIElementPerformAction(command, "AXPress" as CFString)
                switch result {
                case .success:
                    vpnLog.info("Запуск передан команде меню VPN в INCY")
                    return
                case .actionUnsupported, .invalidUIElement, .notImplemented:
                    canUseMenu = false
                    vpnLog.info("Команда меню VPN недоступна, проверяю штатный щит INCY")
                default:
                    throw BridgeError("INCY не подтвердил запуск VPN через меню (код \(result.rawValue)).")
                }
            }

            let shield: AXUIElement
            do {
                shield = try actionControl(.toggle)
            } catch {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                Thread.sleep(forTimeInterval: 0.3)
                continue
            }
            guard whileDisconnected() else { return }
            try press(shield)
            vpnLog.info("Запуск передан штатному щиту INCY")
            return
        }
    }

    private func vpnMenuCommand(_ action: IncyAction, in root: AXUIElement) -> AXUIElement? {
        guard let menuBar = axElement(root, "AXMenuBar"),
              let vpnMenu = axChildren(menuBar).first(where: { normalize(axString($0, "AXTitle")) == "vpn" }) else {
            return nil
        }
        let menuChildren = axChildren(vpnMenu)
        let commands = (menuChildren + menuChildren.flatMap(axChildren)).filter { element in
            isVPNMenuCommand(action, role: axString(element, "AXRole"), identifier: axString(element, "AXIdentifier"),
                             title: axString(element, "AXTitle")) &&
                (attribute(element, "AXEnabled") as? Bool) != false && pressable(element)
        }
        return commands.count == 1 ? commands.first : nil
    }

    private func actionControl(_ action: IncyAction) throws -> AXUIElement {
        let nodes = try snapshot()
        let binding = defaults.data(forKey: "binding." + action.rawValue)
            .flatMap { try? JSONDecoder().decode(Binding.self, from: $0) }
        if let binding {
            let matches = nodes.filter { node in
                guard binding.role == node.role else { return false }
                if !binding.identifier.isEmpty { return binding.identifier == node.identifier }
                return node.path == binding.path && node.strings == binding.labels &&
                    parentRoles(node.element) == binding.parentRoles
            }.filter { pressable($0.element) }
            if matches.count == 1, let item = matches.first {
                return item.element
            }
        }

        let controls = nodes.filter { node in
            action.matchesControl(role: node.role, identifier: node.identifier) && pressable(node.element)
        }
        if controls.count == 1, let control = controls.first {
            return control.element
        }

        let labels = nodes.filter { node in
            node.strings.map(normalize).contains(where: action.labels.contains) && pressable(node.element)
        }
        if labels.count == 1, let item = labels.first {
            return item.element
        }

        if binding != nil {
            throw BridgeError("INCY изменил расположение кнопки «\(action.title)». Назначь её ещё раз.")
        }
        throw BridgeError("Назначь кнопку «\(action.title)» через «Привязать кнопки».")
    }

    func bind(_ action: IncyAction) throws {
        let root = try appRoot()
        guard let point = CGEvent(source: nil)?.location else {
            throw BridgeError("Не удалось определить положение курсора.")
        }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success else {
            throw BridgeError("Наведи курсор на нужную кнопку внутри INCY.")
        }
        let nodes = try snapshot()
        for _ in 0..<8 {
            guard let element = hit else { break }
            var owner: pid_t = 0
            var appPID: pid_t = 0
            AXUIElementGetPid(element, &owner)
            AXUIElementGetPid(root, &appPID)
            guard owner == appPID else { break }
            if pressable(element), let node = nodes.first(where: { CFEqual($0.element, element) }) {
                let binding = Binding(path: node.path, role: node.role, identifier: node.identifier,
                                      labels: node.strings, parentRoles: parentRoles(node.element))
                defaults.set(try JSONEncoder().encode(binding), forKey: "binding." + action.rawValue)
                return
            }
            hit = axElement(element, "AXParent")
        }
        throw BridgeError("Под курсором не нашлась доступная кнопка INCY. Попробуй ещё раз.")
    }

    private func parentRoles(_ element: AXUIElement) -> [String] {
        var roles: [String] = []
        var current = axElement(element, "AXParent")
        for _ in 0..<4 {
            guard let node = current else { break }
            roles.append(axString(node, "AXRole"))
            current = axElement(node, "AXParent")
        }
        return roles
    }

    private func press(_ element: AXUIElement) throws {
        guard (attribute(element, "AXEnabled") as? Bool) != false else {
            throw BridgeError("Кнопка сейчас недоступна в INCY.")
        }
        let result = AXUIElementPerformAction(element, "AXPress" as CFString)
        guard result == .success else {
            throw BridgeError("INCY не подтвердил действие (код \(result.rawValue)). Сверь состояние перед повтором.")
        }
    }
}

private extension String {
    func prefix(whileDroppingLastComponent delimiter: Character) -> SubSequence {
        guard let index = lastIndex(of: delimiter) else { return prefix(0) }
        return self[..<index]
    }
}

final class MenuModel: ObservableObject {
    private let defaults: UserDefaults
    private static let savedServersKey = "savedServers"
    private var savedRows: [ServerRow]

    @Published var state = TunnelState.unknown
    @Published private(set) var rows: [ServerRow]
    @Published private(set) var showingSavedRows: Bool
    @Published var connectedServerID: String?
    @Published var liveCheck: Double?
    @Published var message = ""
    @Published var busy = false
    @Published var needsAccess = false
    @Published var ranked = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let cached = defaults.data(forKey: Self.savedServersKey)
            .flatMap { try? JSONDecoder().decode([ServerRow].self, from: $0) } ?? []
        savedRows = cached
        rows = cached
        showingSavedRows = !cached.isEmpty
    }

    func showLiveServers(_ rows: [ServerRow], liveCheck: Double?, activeID: String?) {
        self.rows = rows
        self.liveCheck = liveCheck
        connectedServerID = state == .connected ? activeID : nil
        showingSavedRows = false
        if rows != savedRows, let data = try? JSONEncoder().encode(rows) {
            savedRows = rows
            defaults.set(data, forKey: Self.savedServersKey)
        }
    }

    func showSavedServers() {
        rows = savedRows
        liveCheck = nil
        connectedServerID = nil
        showingSavedRows = !savedRows.isEmpty
    }

    var displayedRows: [ServerRow] {
        guard ranked else { return rows }
        return rows.enumerated().sorted {
            let lhs = $0.element.latency ?? .infinity
            let rhs = $1.element.latency ?? .infinity
            return lhs == rhs ? $0.offset < $1.offset : lhs < rhs
        }.map(\.element)
    }
}

struct MenuPanel: View {
    static let width: CGFloat = 419

    @ObservedObject var model: MenuModel
    let toggleVPN: () -> Void
    let refreshList: () -> Void
    let action: (IncyAction) -> Void
    let select: (ServerRow) -> Void
    let bind: (IncyAction) -> Void
    let grant: () -> Void
    let openINCYWindow: () -> Void
    let dismiss: () -> Void
    let resize: (CGSize) -> Void

    private let rowHeight: CGFloat = 30
    private let rowSpacing: CGFloat = 1
    private let cornerRadius: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                Button(action: toggleVPN) {
                    Image(systemName: model.state.symbol)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(model.state == .connected ? Color.green : Color.secondary)
                        .frame(width: 31, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.state.toggleTitle)
                .help(model.state.toggleTitle)
                .disabled(model.busy || model.state == .changing)
                VStack(alignment: .leading, spacing: 2) {
                    Text("INCY VPN").font(.headline)
                    Text(model.state.rawValue).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button(action: refreshList) { Image(systemName: "arrow.clockwise") }
                    .help("Перечитать экран INCY")
                    .accessibilityLabel("Перечитать экран INCY")
                    .disabled(model.busy)
            }

            HStack(spacing: 7) {
                ForEach(IncyAction.toolbar) { item in
                    Button { action(item) } label: { Label(item.toolbarTitle, systemImage: item.symbol) }
                        .fixedSize()
                        .accessibilityLabel(item.title)
                        .help(item.title)
                }
            }
            .font(.system(size: 11, weight: .medium))
            .disabled(model.busy || model.needsAccess)

            if model.needsAccess {
                Button("Разрешить универсальный доступ", action: grant)
            }
            if !model.message.isEmpty {
                Text(model.message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let delay = model.liveCheck {
                Text("Проверка VPN: \(delay.formatted()) мс")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text(model.showingSavedRows ? "Сохранённые серверы" : "Серверы").font(.subheadline.weight(.semibold))
                Text("\(model.rows.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Toggle("По пингу", isOn: $model.ranked).toggleStyle(.switch).controlSize(.mini)
                    .font(.caption)
            }
            if !model.rows.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: rowSpacing) {
                        ForEach(model.displayedRows) { row in
                            let connected = model.state == .connected && model.connectedServerID == row.id
                            Button { select(row) } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: connected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(connected ? Color.green : Color.secondary)
                                        .accessibilityHidden(true)
                                    Text(row.flag ?? "")
                                        .font(.system(size: 16))
                                        .frame(width: 22)
                                    Text(row.displayName).lineLimit(1)
                                    Spacer()
                                    HStack(spacing: 4) {
                                        if let ping = row.latency {
                                            Circle().fill(.green).frame(width: 5, height: 5)
                                                .accessibilityHidden(true)
                                            Text("\(ping.formatted()) мс")
                                        } else {
                                            Text("—")
                                        }
                                    }
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 4)
                                .frame(height: rowHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(connected ? "Подключён" : "")
                            .help(row.displayName)
                            .disabled(model.busy)
                        }
                    }
                }
                .frame(height: CGFloat(min(model.rows.count, 8)) * (rowHeight + rowSpacing) - rowSpacing)
            }
            Divider()
            HStack {
                Menu("Привязать кнопки") {
                    ForEach(IncyAction.allCases) { item in
                        Button(item.title) { bind(item) }
                    }
                }
                .fixedSize()
                .disabled(model.busy || model.needsAccess)
                Spacer()
                Button("Открыть окно INCY", action: openINCYWindow).buttonStyle(.plain)
                Button("Выйти") { NSApp.terminate(nil) }.buttonStyle(.plain)
            }
            .font(.caption)
        }
        .padding(15)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(MenuBackdrop(cornerRadius: cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(.primary.opacity(0.23), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .onExitCommand(perform: dismiss)
        .onGeometryChange(for: CGSize.self, of: { $0.size }, action: resize)
    }
}

private struct MenuBackdrop: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .menu
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        title = "INCY VPN"
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        animationBehavior = .none
    }
}

final class MenuController: NSObject, NSApplicationDelegate {
    private let model = MenuModel()
    private let tunnel = Tunnel()
    private let bridge = IncyBridge()
    private let worker = DispatchQueue(label: "IncyMenu.integration", qos: .userInitiated)
    private let panel = StatusPanel()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var hosting: NSHostingController<MenuPanel>?
    private var globalClickMonitor: Any?
    private var localEventMonitor: Any?
    private var timer: Timer?
    private var statusQueued = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(clicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityLabel("INCY VPN")
        button.toolTip = "INCY VPN • левый клик — переключить • правый — серверы"
        let hosting = NSHostingController(rootView: MenuPanel(
            model: model,
            toggleVPN: { [weak self] in self?.toggleVPN() },
            refreshList: { [weak self] in self?.run(wakeINCY: true, needsWindow: true) },
            action: { [weak self] kind in self?.perform(kind) },
            select: { [weak self] row in self?.choose(row) },
            bind: { [weak self] kind in self?.calibrate(kind) },
            grant: { [weak self] in self?.promptForAccess() },
            openINCYWindow: { [weak self] in self?.showINCYWindow() },
            dismiss: { [weak self] in self?.closePanel() },
            resize: { [weak self] size in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.panel.isVisible, let button = self.item.button else { return }
                    self.positionPanel(ofSize: size, below: button)
                }
            }
        ))
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        self.hosting = hosting
        setState(.unknown)
        updateStatus()
        let timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            self?.updateStatus()
        }
        timer.tolerance = 1.5
        self.timer = timer
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp ||
            NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            showOrClose(sender)
            return
        }
        if panel.isVisible {
            closePanel()
        }
        toggleVPN()
    }

    private func toggleVPN() {
        guard !model.busy else { return }
        model.busy = true
        model.message = ""
        setState(.changing)
        worker.async { [self] in
            let initial = tunnel.status()
            switch initial {
            case .connected:
                changeVPN(to: .disconnected) { try tunnel.stop() }
            case .disconnected:
                connectVPN()
            case .changing:
                finishVPNChange(initial, error: BridgeError("Дождись завершения переключения VPN."))
            case .unknown:
                finishVPNChange(initial, error: BridgeError("macOS не показывает состояние профиля INCY. Проверь профиль VPN."))
            }
        }
    }

    private func connectVPN() {
        guard AXIsProcessTrusted() else {
            finishVPNChange(tunnel.status(), error: BridgeError("Для включения разреши «Универсальный доступ» для IncyMenu."))
            return
        }
        if runningINCY() != nil {
            changeVPN(to: .connected) {
                try bridge.startVPN(waitForControls: false) { tunnel.status() == .disconnected }
            }
            return
        }

        openINCY(showWindow: false) { [self] launch in
            worker.async { [self] in
                changeVPN(to: .connected) {
                    try launch.get()
                    try bridge.startVPN(waitForControls: true) { tunnel.status() == .disconnected }
                }
            }
        }
    }

    private func changeVPN(to target: TunnelState, operation: () throws -> Void) {
        do {
            try operation()
            let state = try tunnel.wait(for: target)
            vpnLog.info("macOS подтвердила состояние: \(state.rawValue, privacy: .public)")
            finishVPNChange(state)
        } catch {
            finishVPNChange(tunnel.status(), error: error)
        }
    }

    private func finishVPNChange(_ state: TunnelState, error: Error? = nil) {
        if let error {
            vpnLog.error("Переключение VPN: \(error.localizedDescription, privacy: .public)")
        }
        DispatchQueue.main.async { [self] in
            setState(state)
            model.busy = false
            model.needsAccess = !AXIsProcessTrusted()
            guard let error else {
                if state == .connected && panel.isVisible { reload() }
                return
            }
            model.message = error.localizedDescription
            item.button?.toolTip = error.localizedDescription
            if !panel.isVisible, let button = item.button {
                showOrClose(button)
            }
        }
    }

    private func showINCYWindow() {
        closePanel()
        openINCY(showWindow: true) { [weak self] result in
            guard case .failure(let error) = result else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.model.message = error.localizedDescription
                if !self.panel.isVisible, let button = self.item.button {
                    self.showOrClose(button)
                }
            }
        }
    }

    private func showOrClose(_ button: NSStatusBarButton) {
        if panel.isVisible {
            closePanel()
            return
        }
        guard let hosting, button.window?.screen != nil else { return }
        reload(preserveMessage: true)
        let size = hosting.sizeThatFits(in: CGSize(width: MenuPanel.width, height: .greatestFiniteMagnitude))
        positionPanel(ofSize: size, below: button)
        panel.makeKeyAndOrderFront(nil)
        button.highlight(true)
        monitorPanelEvents()
    }

    private func positionPanel(ofSize size: CGSize, below button: NSStatusBarButton) {
        guard let window = button.window, let screen = window.screen else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        let width = min(ceil(size.width), visible.width)
        let top = min(anchor.minY, visible.maxY) - 1
        let height = min(ceil(size.height), top - visible.minY)
        let left = min(max(anchor.minX, visible.minX), visible.maxX - width)
        let frame = CGRect(x: left, y: top - height, width: width, height: height)
        if frame != panel.frame {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
    }

    private func monitorPanelEvents() {
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown) { [weak self] _ in
            self?.closePanel()
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDown.union(.keyDown)) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                guard event.keyCode == 53 else { return event } // Escape
                self.closePanel()
                return nil
            }
            guard event.window !== self.panel else { return event }
            // Let the status button handle a second click on mouse-up.
            if let button = self.item.button, event.window === button.window,
               button.bounds.contains(button.convert(event.locationInWindow, from: nil)) {
                return event
            }
            self.closePanel()
            return event
        }
    }

    private func closePanel() {
        if let monitor = globalClickMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localEventMonitor { NSEvent.removeMonitor(monitor) }
        globalClickMonitor = nil
        localEventMonitor = nil
        panel.orderOut(nil)
        item.button?.highlight(false)
    }

    private func setState(_ state: TunnelState) {
        model.state = state
        if state != .connected { model.connectedServerID = nil }
        let image = NSImage(systemSymbolName: state.symbol, accessibilityDescription: state.rawValue)
        image?.isTemplate = true
        item.button?.image = image?.withSymbolConfiguration(.init(pointSize: 16, weight: .semibold))
        item.button?.toolTip = "INCY VPN · \(state.rawValue)\nЛевый клик — VPN, правый — серверы"
    }

    private func updateStatus() {
        guard !statusQueued, !model.busy else { return }
        statusQueued = true
        worker.async { [self] in
            let state = tunnel.status()
            DispatchQueue.main.async {
                if !self.model.busy { self.setState(state) }
                self.statusQueued = false
            }
        }
    }

    private func promptForAccess() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) { reload() }
    }

    private func reload(preserveMessage: Bool = false) {
        run(clearMessage: !preserveMessage)
    }

    private func perform(_ kind: IncyAction) {
        run(wakeINCY: true, operation: { try self.bridge.action(kind, waitForControls: $0) }, followUp: true)
    }

    private func choose(_ row: ServerRow) {
        let saved = model.showingSavedRows
        run(wakeINCY: true, needsWindow: true,
            operation: { try self.bridge.select(row, saved: saved, waitForControls: $0) }, followUp: true)
    }

    private func calibrate(_ kind: IncyAction) {
        guard !model.busy else { return }
        model.busy = true
        model.message = ""
        closePanel()
        let alert = NSAlert()
        alert.messageText = "Привязка кнопки «\(kind.title)»"
        alert.informativeText = "Подготовь окно INCY. После нажатия «Начать» у тебя будет 6 секунд, чтобы навести курсор на нужную кнопку. Нажимать саму кнопку INCY не требуется."
        alert.addButton(withTitle: "Начать")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else {
            model.busy = false
            return
        }
        worker.asyncAfter(deadline: .now() + 6) { [self] in
            let result = Result { try bridge.bind(kind) }
            DispatchQueue.main.async {
                self.model.busy = false
                switch result {
                case .success: self.model.message = "Кнопка «\(kind.title)» привязана."
                case .failure(let error): self.model.message = error.localizedDescription
                }
            }
        }
    }

    private func run(clearMessage: Bool = true, wakeINCY: Bool = false, needsWindow: Bool = false,
                     operation: ((Bool) throws -> Void)? = nil,
                     followUp: Bool = false) {
        guard !model.busy else { return }
        model.busy = true
        model.needsAccess = !AXIsProcessTrusted()
        if clearMessage { model.message = "" }
        if wakeINCY && !model.needsAccess {
            worker.async { [self] in
                if runningINCY() == nil || (needsWindow && !bridge.hasWindow()) {
                    openINCY(showWindow: false) { [self] launch in
                        runINCYOperation(launch: launch, waitForControls: true, operation: operation, followUp: followUp)
                    }
                } else {
                    runINCYOperation(launch: .success(()), waitForControls: false, operation: operation, followUp: followUp)
                }
            }
            return
        }
        runINCYOperation(launch: .success(()), waitForControls: false, operation: operation, followUp: followUp)
    }

    private func runINCYOperation(launch: Result<Void, Error>, waitForControls: Bool,
                                  operation: ((Bool) throws -> Void)?, followUp: Bool) {
        worker.async { [self] in
            let command = Result {
                try launch.get()
                try operation?(waitForControls)
            }
            if followUp { Thread.sleep(forTimeInterval: 0.3) }
            let result = launch.flatMap { Result { try bridge.servers(waitForControls: waitForControls && operation == nil) } }
            let state = tunnel.status()
            DispatchQueue.main.async {
                self.setState(state)
                self.model.busy = false
                self.model.needsAccess = !AXIsProcessTrusted()
                switch result {
                case .success(let snapshot):
                    self.model.showLiveServers(snapshot.rows, liveCheck: snapshot.liveCheck, activeID: snapshot.activeID)
                case .failure(let error):
                    self.model.showSavedServers()
                    if self.model.message.isEmpty { self.model.message = error.localizedDescription }
                }
                if case .failure(let error) = command {
                    self.model.message = error.localizedDescription
                }
                if case .success = command, followUp, self.panel.isVisible {
                    self.worker.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        DispatchQueue.main.async { [weak self] in
                            if self?.panel.isVisible == true { self?.reload(preserveMessage: true) }
                        }
                    }
                }
            }
        }
    }
}

if CommandLine.arguments.contains("--self-test") {
    precondition(TunnelState(output: "Connected\nExtended Status") == .connected)
    precondition(TunnelState(output: "Disconnected\n") == .disconnected)
    precondition(TunnelState(output: "Connecting") == .changing)
    precondition(TunnelState(output: "") == .unknown)
    precondition(IncyAction.toggle.matchesControl(role: "AXButton", identifier: "shield"))
    precondition(!IncyAction.toggle.matchesControl(role: "AXImage", identifier: "shield"))
    precondition(!IncyAction.toggle.matchesControl(role: "AXButton", identifier: "bolt.fill"))
    precondition(IncyAction.ping.matchesControl(role: "AXButton", identifier: "bolt.fill"))
    precondition(isVPNMenuCommand(.toggle, role: "AXMenuItem", identifier: "подключить/отключить", title: ""))
    precondition(isVPNMenuCommand(.toggle, role: "AXMenuItem", identifier: "", title: "Подключить/Отключить"))
    precondition(!isVPNMenuCommand(.toggle, role: "AXButton", identifier: "подключить/отключить", title: ""))
    precondition(isVPNMenuCommand(.refresh, role: "AXMenuItem", identifier: "обновить_провайдеры", title: ""))
    precondition(isVPNMenuCommand(.ping, role: "AXMenuItem", identifier: "", title: "Тест задержки"))
    precondition(!isVPNMenuCommand(.ping, role: "AXMenuItem", identifier: "подключить/отключить", title: ""))
    let backgroundLaunch = incyLaunchConfiguration(showWindow: false)
    precondition(backgroundLaunch.hides && !backgroundLaunch.activates && !backgroundLaunch.promptsUserIfNeeded)
    let windowLaunch = incyLaunchConfiguration(showWindow: true)
    precondition(!windowLaunch.hides && windowLaunch.activates)
    precondition(latency("LTE · 27ms") == 27)
    precondition(latency("Проверка: 1083 мс") == 1083)
    precondition(latency("Франкфурт, 12,5 мс") == 12.5)
    precondition(latency("Использовано 9 МБ") == nil)
    precondition(serverFlag(in: ["Резерв", "🇩🇪, Резерв · WS"]) == "🇩🇪")
    precondition(serverFlag(in: ["🇪🇺📱 LTE · По пингу"]) == "🇪🇺")
    precondition(serverFlag(in: ["Нидерланды №1 · TCP"]) == nil)
    let flaggedServer = ServerRow(id: "1", name: "🇪🇺📱 LTE · По пингу", flag: "🇪🇺", latency: 27)
    precondition(flaggedServer.displayName == "📱 LTE · По пингу")
    precondition(activeServerID(in: [flaggedServer], matching: ["🇪🇺 📱 LTE · По пингу"]) == flaggedServer.id)
    precondition(activeServerID(in: [flaggedServer], matching: ["🇩🇪 📱 LTE · По пингу"]) == nil)
    precondition(activeServerID(in: [flaggedServer, flaggedServer], matching: ["📱 LTE · По пингу"]) == nil)
    let testSuite = "local.incy-menu.status.self-test.\(UUID().uuidString)"
    let testDefaults = UserDefaults(suiteName: testSuite)!
    let testModel = MenuModel(defaults: testDefaults)
    testModel.state = .connected
    testModel.showLiveServers([flaggedServer], liveCheck: 20, activeID: flaggedServer.id)
    precondition(!testModel.showingSavedRows && testModel.liveCheck == 20)
    precondition(testModel.connectedServerID == flaggedServer.id)
    testModel.showSavedServers()
    precondition(testModel.showingSavedRows && testModel.rows == [flaggedServer] && testModel.liveCheck == nil)
    precondition(testModel.connectedServerID == nil)
    testModel.state = .disconnected
    testModel.showLiveServers([flaggedServer], liveCheck: nil, activeID: flaggedServer.id)
    precondition(testModel.connectedServerID == nil)
    precondition(MenuModel(defaults: testDefaults).rows == [flaggedServer])
    testDefaults.removePersistentDomain(forName: testSuite)
    print("Самопроверка пройдена. Текущий статус профиля INCY: \(Tunnel().status().rawValue).")
} else if CommandLine.arguments.contains("--diagnose") {
    print("Состояние VPN: \(Tunnel().status().rawValue).")
    print("Универсальный доступ: \(AXIsProcessTrusted() ? "да" : "нет").")
    do {
        let snapshot = try IncyBridge().servers()
        print("Доступных строк серверов: \(snapshot.rows.count).")
    } catch { print(error.localizedDescription) }
} else {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let controller = MenuController()
    application.delegate = controller
    withExtendedLifetime(controller) { application.run() }
}
