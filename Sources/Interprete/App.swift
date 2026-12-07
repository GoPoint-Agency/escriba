import AppKit
import AVFoundation
import ServiceManagement
import UserNotifications

/// Intérprete: traduce en vivo las llamadas. Lo que te dicen lo escuchas en español y lo que dices sale en inglés.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private var translator: LiveTranslator?
    private var translatorStarting = false
    private var voice: VoiceTranslator?
    private var voiceStarting = false
    private var micInstalling = false
    private let captions = CaptionPanel()
    private let ajustes = KeyWindow()
    private var ancla: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        Config.adoptFromEscriba()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        item.menu = menu
        refreshIcon()

        let nc = UNUserNotificationCenter.current()
        nc.delegate = self
        nc.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        AudioDevices.restoreMicIfNeeded()
        installEditMenu()
        let sala = Config.roomCode
        if !sala.isEmpty { Sala.entrar(sala) }   // vuelve a la sala de equipo en que estaba
        // Escriba deja fuera de sus grabaciones la voz traducida de Intérprete. Para eso el sistema tiene que ver
        // a Intérprete como una app con ventanas: una ventana invisible de 1 punto lo asegura.
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.backgroundColor = .clear; w.isOpaque = false; w.alphaValue = 0.01
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        w.orderFrontRegardless()
        ancla = w
        let auto = CommandLine.arguments.contains { $0.hasPrefix("--autotest-") }
        if Config.apiKey == nil, !auto { ajustes.show() }
        log("Intérprete iniciado (micrófono=\(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized), clave=\(Config.apiKey != nil), micrófono virtual=\(AudioDevices.virtualMic != nil))")
        if CommandLine.arguments.contains("--autotest-voz") {   // prueba: traduce unos segundos de voz (o de ESCRIBA_VOZ_ARCHIVO)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.toggleVoice() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3 + AppDelegate.testSeconds(17)) {
                if self.voice != nil { self.toggleVoice() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) }
            }
        }
        if CommandLine.arguments.contains("--autotest-interprete") {   // prueba: los dos sentidos
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.toggleInterpreter() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2 + AppDelegate.testSeconds(22)) {
                log("Prueba: traductor=\(self.translator != nil) voz=\(self.voice != nil)")
                self.toggleInterpreter()
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) }
            }
        }
        if CommandLine.arguments.contains("--autotest-traducir") {   // prueba: traduce lo que suene en el Mac
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.toggleTranslate() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2 + AppDelegate.testSeconds(30)) {
                if self.translator != nil { self.toggleTranslate() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { NSApp.terminate(nil) }
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        AudioDevices.restoreMicIfNeeded()   // por si se sale con la traducción de voz activa
    }

    /// Duración de las pruebas automáticas (ESCRIBA_PRUEBA_S la cambia).
    static func testSeconds(_ normal: Double) -> Double {
        Double(ProcessInfo.processInfo.environment["ESCRIBA_PRUEBA_S"] ?? "") ?? normal
    }

    // MARK: Ícono

    private func refreshIcon() {
        guard let b = item.button else { return }
        let active = translator != nil || voice != nil
        let img = NSImage(systemSymbolName: active ? "globe" : "bubble.left.and.bubble.right", accessibilityDescription: "Intérprete")
        img?.isTemplate = true
        b.image = img
        b.contentTintColor = active ? .systemOrange : nil
    }

    // MARK: Menú

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        if Config.apiKey != nil, AudioDevices.virtualMic != nil {
            let both = translator != nil && voice != nil
            let busy = translatorStarting || voiceStarting
            let i = NSMenuItem(title: both ? "Detener modo intérprete" : (busy ? "Conectando el modo intérprete…" : "Modo intérprete: traducir en los dos sentidos"),
                               action: busy ? nil : #selector(toggleInterpreter), keyEquivalent: "")
            i.target = self
            i.isEnabled = !busy
            i.toolTip = "Tú escuchas en español y a ti te escuchan en inglés. Usa audífonos. Cuesta cerca de 4 dólares por hora."
            m.addItem(i)
        }
        if let t = translator {
            m.addItem(withTitle: "Detener traducción", action: #selector(toggleTranslate), keyEquivalent: "").target = self
            let secs = Date().timeIntervalSince(t.startDate)
            let cost = String(format: "%.2f", secs / 60 * TranslateSocket.dollarsPerMinute).replacingOccurrences(of: ".", with: ",")
            let info = NSMenuItem(title: "Traduciendo: \(reloj(secs)) (cerca de US$ \(cost))", action: nil, keyEquivalent: "")
            info.isEnabled = false
            m.addItem(info)
        } else if translatorStarting {
            let i = NSMenuItem(title: "Conectando la traducción…", action: nil, keyEquivalent: "")
            i.isEnabled = false
            m.addItem(i)
        } else if Config.apiKey != nil {
            let i = NSMenuItem(title: "Traducir al español lo que escucho", action: #selector(toggleTranslate), keyEquivalent: "")
            i.target = self
            i.toolTip = "Usa audífonos. La voz en español sale por OpenAI y cuesta cerca de 2 dólares por hora."
            m.addItem(i)
        } else {
            let i = NSMenuItem(title: "Traducción en vivo: necesita la clave de OpenAI", action: nil, keyEquivalent: "")
            i.isEnabled = false
            m.addItem(i)
        }
        if Config.apiKey != nil, #available(macOS 14.2, *) {
            // Cuánto se oye a la otra persona por debajo de la traducción.
            let vol = NSMenuItem(title: "Volumen de la voz original", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let current = Config.originalVolume
            for (k, p) in AppDelegate.originalPresets.enumerated() {
                let i = NSMenuItem(title: p.name, action: #selector(setOriginalVolume(_:)), keyEquivalent: "")
                i.target = self
                i.tag = k
                i.state = abs(p.idle - current) < 0.011 ? .on : .off
                sub.addItem(i)
            }
            vol.submenu = sub
            m.addItem(vol)
        }
        if Config.apiKey != nil {
            let lang = AppDelegate.languageNames[Config.translateTo] ?? "tu idioma"
            let nr = NSMenuItem(title: "No repetir lo que ya viene en \(lang)", action: #selector(toggleNoRepeat), keyEquivalent: "")
            nr.target = self
            nr.state = Config.noRepeatMyLanguage ? .on : .off
            nr.toolTip = "Si alguien en la llamada ya habla en \(lang), no se traduce ni se repite: se le oye tal cual, a volumen normal."
            m.addItem(nr)
            m.addItem(roomMenu())
        }
        if let v = voice {
            m.addItem(withTitle: "Detener traducción de mi voz", action: #selector(toggleVoice), keyEquivalent: "").target = self
            let secs = Date().timeIntervalSince(v.startDate)
            let cost = String(format: "%.2f", secs / 60 * TranslateSocket.dollarsPerMinute).replacingOccurrences(of: ".", with: ",")
            let info = NSMenuItem(title: "Te escuchan en inglés: \(reloj(secs)) (cerca de US$ \(cost)). Micrófono en la reunión: \(v.deviceName)", action: nil, keyEquivalent: "")
            info.isEnabled = false
            m.addItem(info)
        } else if voiceStarting {
            let i = NSMenuItem(title: "Conectando la traducción de tu voz…", action: nil, keyEquivalent: "")
            i.isEnabled = false
            m.addItem(i)
        } else if Config.apiKey != nil {
            if AudioDevices.virtualMic != nil {
                let i = NSMenuItem(title: "Traducir mi voz al inglés para los demás", action: #selector(toggleVoice), keyEquivalent: "")
                i.target = self
                i.toolTip = "Escriba cambia el micrófono del sistema mientras dura. Cuesta cerca de 2 dólares por hora."
                m.addItem(i)
            } else {
                let i = NSMenuItem(title: micInstalling ? "Instalando el micrófono virtual…" : "Traducir mi voz: instalar el micrófono virtual…",
                                   action: micInstalling ? nil : #selector(installVirtualMic), keyEquivalent: "")
                i.target = self
                i.isEnabled = !micInstalling
                i.toolTip = "Baja BlackHole, un micrófono virtual gratuito, y lo instala. Te pide la clave del Mac una vez."
                m.addItem(i)
            }
        }
        if Config.apiKey != nil, AudioDevices.virtualMic != nil {
            // Cuánto oyen los demás tu voz original por debajo de la traducción.
            let own = NSMenuItem(title: "Mi voz original de fondo (para quien me escucha)", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let current = Config.ownVoiceVolume
            for (k, p) in AppDelegate.ownVoicePresets.enumerated() {
                let i = NSMenuItem(title: p.name, action: #selector(setOwnVoiceVolume(_:)), keyEquivalent: "")
                i.target = self
                i.tag = k
                i.state = abs(p.volume - current) < 0.011 ? .on : .off
                sub.addItem(i)
            }
            own.submenu = sub
            m.addItem(own)
            // Con qué voz sale la traducción hacia los demás.
            let vz = NSMenuItem(title: "Voz con que me escuchan", action: nil, keyEquivalent: "")
            let vsub = NSMenu()
            for (k, p) in AppDelegate.voiceChoices.enumerated() {
                let i = NSMenuItem(title: p.name, action: #selector(setVoiceChoice(_:)), keyEquivalent: "")
                i.target = self
                i.tag = k
                i.state = p.key == Config.voiceChoice ? .on : .off
                vsub.addItem(i)
            }
            vz.submenu = vsub
            vz.toolTip = "Automática: la elige el traductor imitando tu voz, es lo más rápido. Hombre o Mujer: voz fija; la traducción parte cerca de 1,5 segundos más tarde y cuesta más."
            m.addItem(vz)
        }
        if translator != nil || Config.apiKey != nil {
            let c = NSMenuItem(title: "Mostrar subtítulos de la traducción", action: #selector(toggleCaptions), keyEquivalent: "")
            c.target = self
            c.state = Config.showCaptions ? .on : .off
            m.addItem(c)
        }
        m.addItem(.separator())
        let perms = NSMenuItem(title: "Permisos", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let i1 = NSMenuItem(title: (mic ? "✓ " : "✗ ") + "Micrófono", action: #selector(openMicSettings), keyEquivalent: "")
        i1.target = self
        sub.addItem(i1)
        let i2 = NSMenuItem(title: "Audio del sistema (para escuchar la llamada)…", action: #selector(openAudioSettings), keyEquivalent: "")
        i2.target = self
        sub.addItem(i2)
        perms.submenu = sub
        m.addItem(perms)
        m.addItem(withTitle: Config.apiKey != nil ? "Clave de OpenAI…" : "Poner la clave de OpenAI…", action: #selector(openAjustes), keyEquivalent: ",").target = self
        let login = NSMenuItem(title: "Abrir al iniciar sesión", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(login)
        m.addItem(withTitle: "Salir de Intérprete", action: #selector(quit), keyEquivalent: "q").target = self
    }

    // MARK: Traducción en vivo

    /// Volumen del original: cuando la traducción calla y mientras habla.
    static let originalPresets: [(name: String, idle: Double, ducked: Double)] = [
        ("Apagada", 0, 0), ("Muy baja", 0.05, 0.02), ("Baja (recomendada)", 0.10, 0.04), ("Media", 0.20, 0.08),
        ("Alta", 0.40, 0.16), ("Muy alta (reuniones con gente que habla español)", 0.70, 0.28),
    ]

    /// Tu voz original en el micrófono que escuchan los demás.
    static let ownVoicePresets: [(name: String, volume: Double)] = [
        ("Apagada", 0), ("Muy baja", 0.05), ("Baja (recomendada)", 0.10), ("Media", 0.20),
        ("Alta", 0.40), ("Muy alta (reuniones con gente que habla español)", 0.70),
    ]

    /// Nombre del idioma en el menú.
    static let languageNames = ["es": "español", "en": "inglés", "pt": "portugués", "de": "alemán", "fr": "francés",
                                "it": "italiano", "zh": "chino", "ko": "coreano", "ja": "japonés"]

    static let voiceChoices: [(name: String, key: String)] = [
        ("Automática (la más rápida)", "auto"), ("Hombre (voz fija)", "hombre"), ("Mujer (voz fija)", "mujer"),
    ]

    @objc private func setVoiceChoice(_ sender: NSMenuItem) {
        let p = AppDelegate.voiceChoices[sender.tag]
        try? Config.update(["voz_traduccion": p.key])
        if voice != nil { notify("Voz de la traducción", "El cambio se aplica la próxima vez que actives la traducción de tu voz.") }
    }

    @objc private func setOwnVoiceVolume(_ sender: NSMenuItem) {
        let p = AppDelegate.ownVoicePresets[sender.tag]
        try? Config.update(["mi_voz_original": p.volume])
        voice?.setOwnVoice(p.volume)
    }

    @objc private func setOriginalVolume(_ sender: NSMenuItem) {
        let p = AppDelegate.originalPresets[sender.tag]
        try? Config.update(["volumen_original": p.idle, "volumen_original_con_voz": p.ducked])
        translator?.setOriginalLevels(idle: p.idle, ducked: p.ducked)
    }

    @objc private func toggleVoiceToRoom() {
        try? Config.update(["voz_a_la_sala": !Config.voiceToRoom])
        notify("Sala de equipo", "El cambio se aplica la próxima vez que actives la traducción.")
    }

    @objc private func toggleVoiceFromRoom() {
        try? Config.update(["voz_de_la_sala": !Config.voiceFromRoom])
        notify("Sala de equipo", "El cambio se aplica la próxima vez que actives la traducción.")
    }

    @objc private func toggleNoRepeat() {
        try? Config.update(["no_repetir_mi_idioma": !Config.noRepeatMyLanguage])
        if translator != nil { notify("Intérprete", "El cambio se aplica la próxima vez que actives la traducción de lo que escuchas.") }
    }

    // MARK: Sala de equipo

    private func roomMenu() -> NSMenuItem {
        let sala = Sala.actual
        var title = "Sala de equipo"
        if let s = sala {
            let n = s.compas.conectados
            title += s.conectada ? ": \(SalaCodigo.bonito(s.codigo)) (\(n) conectado\(n == 1 ? "" : "s"))"
                                 : ": \(SalaCodigo.bonito(s.codigo)) (conectando…)"
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        func add(_ t: String, _ a: Selector) { sub.addItem(withTitle: t, action: a, keyEquivalent: "").target = self }
        if sala == nil {
            add("Crear una sala y copiar el código…", #selector(roomCreate))
            add("Unirme con un código…", #selector(roomJoin))
        } else {
            add("Ver el código de mi sala…", #selector(roomShow))
            add("Salir de la sala", #selector(roomLeave))
        }
        let toRoom = NSMenuItem(title: "Mandar mi voz original a la sala", action: #selector(toggleVoiceToRoom), keyEquivalent: "")
        toRoom.target = self
        toRoom.state = Config.voiceToRoom ? .on : .off
        toRoom.toolTip = "Tus compañeros de la sala te escuchan con tu propia voz en vez de tu traducción. El cliente sigue escuchando la traducción por la llamada."
        sub.addItem(toRoom)
        let fromRoom = NSMenuItem(title: "Oír a mis compañeros con su propia voz", action: #selector(toggleVoiceFromRoom), keyEquivalent: "")
        fromRoom.target = self
        fromRoom.state = Config.voiceFromRoom ? .on : .off
        fromRoom.toolTip = "Mientras habla un compañero de la sala, suena su voz original y se calla lo que llega por la llamada (su traducción)."
        sub.addItem(fromRoom)
        let info = NSMenuItem(title: "Para reuniones donde varios usan Intérprete", action: nil, keyEquivalent: "")
        info.isEnabled = false
        sub.addItem(info)
        item.submenu = sub
        item.toolTip = "Las apps de Intérprete de una misma reunión se avisan qué traducción emite cada una, para no traducirla de vuelta. Solo viajan esos avisos, nunca el audio."
        return item
    }

    private func enterRoom(_ codigo: String) {
        try? Config.update(["sala_codigo": codigo.isEmpty ? nil : codigo])
        Sala.entrar(codigo)
        if translator != nil { notify("Sala de equipo", "Para que la sala se aplique a lo que escuchas, detén y vuelve a activar la traducción.") }
    }

    /// Ventana simple con un campo de texto. Devuelve lo escrito, o nil si se cancela.
    @discardableResult
    private func askText(_ title: String, _ text: String, value: String = "", editable: Bool = true,
                         buttons: [String]) -> (button: Int, text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        f.stringValue = value
        f.isEditable = editable
        f.isSelectable = true
        f.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        f.placeholderString = "ABCD-2345"
        a.accessoryView = f
        for b in buttons { a.addButton(withTitle: b) }
        NSApp.activate(ignoringOtherApps: true)
        a.window.initialFirstResponder = f
        let r = a.runModal()
        return (r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue, f.stringValue)
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @objc private func roomCreate() {
        let codigo = SalaCodigo.nuevo()
        enterRoom(codigo)
        let b = SalaCodigo.bonito(codigo)
        copy(b)
        log("Sala creada: \(b)")
        askText("Sala creada", "Ya copié el código. Pásaselo a tus compañeros que usan Intérprete en esta reunión: ellos lo pegan en «Sala de equipo > Unirme con un código».",
                value: b, editable: false, buttons: ["Listo"])
    }

    @objc private func roomJoin() {
        let r = askText("Unirme a una sala", "Pega el código de sala que te pasó tu compañero.", buttons: ["Unirme", "Cancelar"])
        guard r.button == 0 else { return }
        let codigo = SalaCodigo.limpiar(r.text)
        guard !codigo.isEmpty else {
            notify("Sala de equipo", "Ese código no es válido. Son 8 letras y números, por ejemplo ABCD-2345.")
            return
        }
        enterRoom(codigo)
        notify("Sala de equipo", "Entraste a la sala \(SalaCodigo.bonito(codigo)).")
    }

    @objc private func roomShow() {
        guard let s = Sala.actual else { return }
        let b = SalaCodigo.bonito(s.codigo)
        let r = askText("Código de tu sala", "Para compartirlo con los compañeros de la reunión que usan Intérprete.",
                        value: b, editable: false, buttons: ["Copiar", "Cerrar"])
        if r.button == 0 { copy(b) }
    }

    @objc private func roomLeave() {
        enterRoom("")
        notify("Sala de equipo", "Saliste de la sala.")
    }

    @objc private func toggleTranslate() {
        if let t = translator {
            translator = nil
            captions.hide()
            refreshIcon()
            Task { @MainActor in await t.stop() }
            return
        }
        guard !translatorStarting else { return }
        guard Config.apiKey != nil else { notify("Traducción", "Hace falta la clave de OpenAI."); ajustes.show(); return }
        translatorStarting = true
        let t = LiveTranslator()
        t.onText = { [weak self] d in self?.captions.append(d) }
        t.onAutoStop = { [weak self] reason in
            guard let self, self.translator === t else { return }
            self.translator = nil
            self.captions.hide()
            self.refreshIcon()
            self.notify("Traducción detenida", reason)
        }
        Task { @MainActor in
            do {
                try await t.start(language: Config.translateTo)
                self.translator = t
                if Config.showCaptions { self.captions.show() }
            } catch {
                self.notify("No pude empezar a traducir", error.localizedDescription)
                if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
            }
            self.translatorStarting = false
            self.refreshIcon()
        }
    }

    /// Los dos sentidos a la vez: prende lo que falte o, si ya están los dos, apaga ambos.
    @objc private func toggleInterpreter() {
        if translator != nil && voice != nil {
            toggleTranslate()
            toggleVoice()
            return
        }
        if translator == nil && !translatorStarting { toggleTranslate() }
        if voice == nil && !voiceStarting { toggleVoice() }
    }

    @objc private func toggleVoice() {
        if let v = voice {
            voice = nil
            refreshIcon()
            Task { @MainActor in await v.stop() }
            return
        }
        guard !voiceStarting else { return }
        voiceStarting = true
        let v = VoiceTranslator()
        v.onAutoStop = { [weak self] reason in
            guard let self, self.voice === v else { return }
            self.voice = nil
            self.refreshIcon()
            self.notify("Traducción de tu voz detenida", reason)
        }
        v.onWarning = { [weak self] m in self?.notify("Traducción de tu voz", m) }
        Task { @MainActor in
            do {
                try await v.start(language: Config.voiceTo)
                self.voice = v
                self.notify("Te escuchan en inglés", "Hablas por «\(v.micName)». En la llamada deja el micrófono en «ajustes del sistema» o elige \(v.deviceName).")
            } catch {
                self.notify("No pude traducir tu voz", error.localizedDescription)
            }
            self.voiceStarting = false
            self.refreshIcon()
        }
    }

    @objc private func installVirtualMic() {
        guard !micInstalling else { return }
        guard translator == nil, voice == nil else {
            notify("Micrófono virtual", "Detén la traducción antes de instalarlo: el audio del Mac se corta un par de segundos.")
            return
        }
        micInstalling = true
        notify("Micrófono virtual", "Descargando. En unos segundos el Mac te pide tu clave para instalarlo.")
        Task.detached {
            let r = await VirtualMicInstaller.install()
            await MainActor.run {
                self.micInstalling = false
                switch r {
                case .installed:
                    self.notify("Micrófono virtual instalado", "Ya puedes usar «Traducir mi voz» y el modo intérprete desde el menú de Intérprete.")
                case .needsRestart:
                    self.notify("Falta reiniciar el Mac", "El micrófono virtual quedó instalado. Reinicia el Mac y «Traducir mi voz» aparecerá en el menú de Intérprete.")
                    let a = NSAlert()
                    a.messageText = "Reinicia el Mac para terminar"
                    a.informativeText = "El micrófono virtual ya quedó instalado. Después de reiniciar, «Traducir mi voz» y el modo intérprete aparecen en el menú de Intérprete. No hace falta instalar nada más."
                    a.addButton(withTitle: "Entendido")
                    NSApp.activate(ignoringOtherApps: true)
                    a.runModal()
                case .canceled:
                    break
                case .failed(let m):
                    self.notify("No pude instalar el micrófono virtual", "\(m) Te abro la página para instalarlo a mano.")
                    NSWorkspace.shared.open(VirtualMicInstaller.website)
                }
            }
        }
    }

    @objc private func toggleCaptions() {
        let on = !Config.showCaptions
        try? Config.update(["subtitulos": on])
        if translator != nil { if on { captions.show() } else { captions.hide() } }
    }

    // MARK: Acciones

    @objc private func openMicSettings() { openPrivacy("Privacy_Microphone") }
    @objc private func openAudioSettings() { openPrivacy("Privacy_ScreenCapture") }
    @objc private func openAjustes() { ajustes.show() }
    @objc private func quit() { NSApp.terminate(nil) }

    private func openPrivacy(_ anchor: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(u) }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { notify("Intérprete", "No pude cambiar el inicio automático: \(error.localizedDescription)") }
    }

    /// Sin un menú Editar, Cmd+V no pega en los campos de texto de una app de barra de menú.
    private func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Editar")
        edit.addItem(withTitle: "Cortar", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copiar", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Pegar", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Seleccionar todo", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(NSMenuItem())
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    // MARK: Avisos

    func notify(_ title: String, _ body: String) {
        log("Aviso: \(title): \(body)")
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}
