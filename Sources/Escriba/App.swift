import AppKit
import AVFoundation
import ApplicationServices
import ScreenCaptureKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private var capture: LiveCapture?
    private var recordStart = Date()
    private var tick: Timer?
    private let dictation = Dictation()
    private var dictState: Dictation.State = .idle
    private var processing: [String] = []   // mensajes de reuniones en proceso
    private var lastDoc: URL?
    private var busyDirs = Set<String>()
    private let setup = SetupWindow()
    /// Aviso flotante mientras se graba, para que no se te olvide que sigue andando.
    private let panel = RecordingPanel()
    private var silence = SilenceWatch(askAfter: 0, stopAfter: 0)
    private var silenceState: SilenceWatch.State = .normal
    /// Tiempo grabado del último aviso de silencio con sonido, y si ya se avisó el último minuto antes de detenerse sola.
    private var silenceChimedAt: Double?
    private var finalWarned = false
    /// Tiempo grabado en que tocaba detenerse sola pero había una frase en curso: se espera a que se cierre (55 s como máximo).
    private var stopPendingAt: Double?
    /// Segundos de pausa en que se recordó la pausa por última vez.
    private var pauseRemindedAt: Double?
    /// Se cortó el audio del Mac en esta grabación: se sigue con las reglas de una reunión presencial.
    private var systemAudioLost = false
    /// Si es una llamada: otra app tuvo el micrófono abierto durante la grabación (se mira cada 5 segundos).
    private var callSignal = CallSignal()
    private var ticks = 0
    /// La última voz de los demás ya informada a la señal de llamada.
    private var othersSeen: Double?
    /// Mientras la grabación está partiendo (tarda un par de segundos), no se puede iniciar otra.
    private var starting = false
    private let autotest = CommandLine.arguments.contains("--autotest")

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        item.menu = menu
        refreshIcon()

        let nc = UNUserNotificationCenter.current()
        nc.delegate = self
        nc.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        // Los avisos de «nadie habla» y de la pausa traen botones, para responder sin buscar la cápsula.
        let stop = UNNotificationAction(identifier: "detener", title: "Detener grabación", options: [])
        let keep = UNNotificationAction(identifier: "seguir", title: "Seguir grabando", options: [])
        let resume = UNNotificationAction(identifier: "reanudar", title: "Reanudar", options: [])
        nc.setNotificationCategories([
            UNNotificationCategory(identifier: "grabando", actions: [keep, stop], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "pausa", actions: [resume, stop], intentIdentifiers: [], options: []),
        ])
        panel.onPauseToggle = { [weak self] in self?.togglePause() }
        panel.onStop = { [weak self] in if let c = self?.capture { self?.stopRecording(c) } }
        panel.onKeep = { [weak self] in self?.keepRecording() }
        panel.onRestart = { [weak self] in self?.startRecording() }

        dictation.onState = { [weak self] s in
            guard let self else { return }
            // Tus dictados con ⌥ también los oye el micrófono de la reunión: se marcan para que no cuenten como voz de la reunión.
            if let c = self.capture {
                if s == .listening, self.dictState != .listening { c.session.voice.dictationBegan(at: c.recorded) }
                if s != .listening, self.dictState == .listening { c.session.voice.dictationEnded(at: c.recorded) }
            }
            self.dictState = s
            self.refreshIcon()
        }
        dictation.onMessage = { [weak self] m in self?.notify("Dictado", m) }
        // En la prueba automática no se instala el dictado: habría dos Escriba escribiendo a la vez.
        if !CommandLine.arguments.contains("--autotest") { dictation.install() }

        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        installEditMenu()
        if !Config.configured { setup.show() } else if let m = Engine.missing { notify("Escriba", m) }
        log("Escriba iniciado (micrófono=\(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized), accesibilidad=\(AXIsProcessTrusted()), pantalla=\(CGPreflightScreenCaptureAccess()))")
        if autotest {
            // Prueba: graba sola unos 20 segundos, procesa y se cierra.
            // ESCRIBA_AUTOTEST_PAUSA: pausa del segundo 6 al 12 de la grabación (el audio debe salir 6 s más corto).
            // ESCRIBA_AUTOTEST_S: a los cuántos segundos detener (0: no la detiene; sirve para probar que se detenga sola).
            // ESCRIBA_AUTOTEST_LLAMADA: hace como si al partir hubiera sido una llamada (idas y vueltas con los demás),
            // para probar el aviso de silencio y que se detenga sola.
            let env = ProcessInfo.processInfo.environment
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.startRecording() }
            if env["ESCRIBA_AUTOTEST_PAUSA"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { if self.capture?.isPaused == false { self.togglePause() } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 14) { if self.capture?.isPaused == true { self.togglePause() } }
            }
            let stopAt = Double(env["ESCRIBA_AUTOTEST_S"] ?? "") ?? 24
            if stopAt > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + stopAt) { if let c = self.capture { self.stopRecording(c) } }
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) { LocalWhisper.shutdown() }

    // MARK: Ícono

    private func refreshIcon() {
        guard let b = item.button else { return }
        if let c = capture {
            // Grabando: una píldora roja con el reloj, que se nota en cualquier barra (amarilla en pausa).
            let glyph: String
            switch dictState {
            case .listening: glyph = "mic.fill"
            case .transcribing: glyph = "ellipsis"
            case .idle: glyph = c.isPaused ? "pause.fill" : StatusPill.recordingGlyph
            }
            var text = MeetingSession.clock(c.recorded)
            if dictState != .idle, dictation.translating { text = Config.dictationLanguage.uppercased() + " " + text }
            // En pausa sigue amarilla aunque estés dictando (el micrófono va adentro): la barra nunca dice «grabando» en pausa.
            b.image = StatusPill.image(glyph: glyph, text: text, paused: c.isPaused)
            b.contentTintColor = nil
            b.title = ""
            b.imagePosition = .imageOnly
            b.setAccessibilityLabel(c.isPaused ? "Escriba: grabación en pausa, \(text)" : "Escriba: grabando, \(text)")
            return
        }
        var symbol = "waveform"
        var tint: NSColor? = nil
        var title = ""
        switch dictState {
        case .listening: symbol = "mic.fill"; tint = .systemRed
        case .transcribing: symbol = "ellipsis.circle"
        case .idle: if !processing.isEmpty { symbol = "doc.text.magnifyingglass" }
        }
        // Dictado traducido: al lado del micrófono se ve a qué idioma va a salir.
        if dictState != .idle, dictation.translating { title = " " + Config.dictationLanguage.uppercased() }
        b.setAccessibilityLabel("Escriba")
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Escriba")
        img?.isTemplate = true
        b.image = img
        b.contentTintColor = tint
        b.title = title
        b.imagePosition = .imageLeading
    }

    // MARK: Menú

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        if let c = capture {
            // Cada opción recuerda de qué grabación es: si mientras el menú está abierto la grabación se detiene sola,
            // «Detener» no puede terminar empezando otra.
            if case .asking = silenceState {
                let keep = NSMenuItem(title: "Seguir grabando (la reunión sigue)", action: #selector(keepFromMenu(_:)), keyEquivalent: "")
                keep.target = self
                keep.representedObject = c.session.id
                m.addItem(keep)
            }
            let stop = NSMenuItem(title: "Detener y transcribir reunión", action: #selector(stopFromMenu(_:)), keyEquivalent: "")
            stop.target = self
            stop.representedObject = c.session.id
            m.addItem(stop)
            let pause = NSMenuItem(title: c.isPaused ? "Reanudar grabación" : "Pausar grabación", action: #selector(pauseFromMenu(_:)), keyEquivalent: "")
            pause.target = self
            pause.representedObject = c.session.id
            m.addItem(pause)
            let t = NSMenuItem(title: "\(c.isPaused ? "En pausa" : "Grabando"): \(MeetingSession.clock(c.recorded))", action: nil, keyEquivalent: "")
            t.isEnabled = false
            m.addItem(t)
        } else if starting {
            let s = NSMenuItem(title: "Iniciando la grabación…", action: nil, keyEquivalent: "")
            s.isEnabled = false
            m.addItem(s)
        } else {
            m.addItem(withTitle: "Grabar reunión", action: #selector(startFromMenu), keyEquivalent: "").target = self
        }
        for p in processing {
            let i = NSMenuItem(title: p, action: nil, keyEquivalent: "")
            i.isEnabled = false
            m.addItem(i)
        }
        if let d = lastDoc {
            let i = NSMenuItem(title: "Abrir última reunión", action: #selector(openLast), keyEquivalent: "")
            i.target = self
            i.toolTip = d.lastPathComponent
            m.addItem(i)
        }
        m.addItem(.separator())
        let hint = NSMenuItem(title: "Dictar: mantén apretada ⌥ derecha", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(hint)
        if Config.apiKey != nil {
            // Dictas en español y el texto sale en el idioma elegido aquí.
            let current = Config.dictationLanguage
            let name = Config.dictationLanguages.first { $0.code == current }?.name ?? current
            let tr = NSMenuItem(title: "Dictar traducido: ⌥ + ⇧ derechas (\(name))", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for (k, l) in Config.dictationLanguages.enumerated() {
                let i = NSMenuItem(title: l.name, action: #selector(setDictationLanguage(_:)), keyEquivalent: "")
                i.target = self
                i.tag = k
                i.state = l.code == current ? .on : .off
                sub.addItem(i)
            }
            tr.submenu = sub
            m.addItem(tr)
        } else {
            let tr = NSMenuItem(title: "Dictar traducido: necesita la clave de OpenAI", action: nil, keyEquivalent: "")
            tr.isEnabled = false
            m.addItem(tr)
        }
        // La traducción de llamadas se mudó a la app Intérprete: quien actualiza la busca aquí.
        let inter = NSMenuItem(title: "Traducir llamadas: app Intérprete…", action: #selector(openInterprete), keyEquivalent: "")
        inter.target = self
        m.addItem(inter)
        m.addItem(.separator())
        let out = Config.outputFolder()
        m.addItem(withTitle: out.isDrive ? "Abrir carpeta en Google Drive" : "Abrir carpeta de reuniones (local)",
                  action: #selector(openFolder), keyEquivalent: "").target = self
        if !out.isDrive {
            let w = NSMenuItem(title: "Google Drive para escritorio no está instalado", action: nil, keyEquivalent: "")
            w.isEnabled = false
            m.addItem(w)
        }
        let rec = recoverable()
        if !rec.isEmpty {
            m.addItem(withTitle: "Recuperar \(rec.count) grabación(es) interrumpida(s)", action: #selector(recover), keyEquivalent: "").target = self
        }
        m.addItem(.separator())
        let perms = NSMenuItem(title: "Permisos", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        func perm(_ title: String, _ ok: Bool, _ sel: Selector) {
            let i = NSMenuItem(title: (ok ? "✓ " : "✗ ") + title, action: sel, keyEquivalent: "")
            i.target = self
            sub.addItem(i)
        }
        perm("Micrófono", AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, #selector(openMicSettings))
        perm("Accesibilidad (para escribir el dictado)", AXIsProcessTrusted(), #selector(openAXSettings))
        perm("Grabación de pantalla y audio del sistema", CGPreflightScreenCaptureAccess(), #selector(openScreenSettings))
        perms.submenu = sub
        m.addItem(perms)
        let engine = Config.isLocal ? "Whisper en este Mac" : "OpenAI"
        let extra = Config.apiKey != nil ? " + resumen" : " (sin resumen)"
        m.addItem(withTitle: "Ajustes… (\(engine)\(extra))", action: #selector(openSetup), keyEquivalent: ",").target = self
        let aviso = NSMenuItem(title: "Aviso en pantalla mientras grabo", action: #selector(toggleRecordingPanel), keyEquivalent: "")
        aviso.target = self
        aviso.state = Config.showRecordingPanel ? .on : .off
        aviso.toolTip = "Una cápsula flotante con el tiempo grabado, pausa y detener, para que no se te olvide que sigue grabando."
        m.addItem(aviso)
        let sola = NSMenuItem(title: "Detener sola si la llamada terminó", action: #selector(toggleAutoStop), keyEquivalent: "")
        sola.target = self
        sola.state = Config.autoStop ? .on : .off
        sola.toolTip = "En una llamada (Meet, Zoom, Teams, WhatsApp u otra app con el micrófono abierto; macOS 14.2 o más nuevo), si los demás dejan de oírse por \(Int(Config.silenceAskMinutes)) min, Escriba te pregunta si la reunión terminó. Si nadie responde y no habla nadie por \(Int(Config.silenceStopMinutes)) min, detiene la grabación y quita el silencio del final. En una reunión presencial solo pregunta."
        m.addItem(sola)
        let login = NSMenuItem(title: "Abrir al iniciar sesión", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(login)
        m.addItem(withTitle: "Salir de Escriba", action: #selector(quit), keyEquivalent: "q").target = self
    }

    // MARK: Reunión

    @objc private func startFromMenu() { startRecording() }

    @objc private func stopFromMenu(_ sender: NSMenuItem) {
        guard let c = capture, c.session.id == sender.representedObject as? String else { return }
        stopRecording(c)
    }

    @objc private func pauseFromMenu(_ sender: NSMenuItem) {
        guard let c = capture, c.session.id == sender.representedObject as? String else { return }
        togglePause()
    }

    @objc private func keepFromMenu(_ sender: NSMenuItem) {
        guard let c = capture, c.session.id == sender.representedObject as? String else { return }
        keepRecording()
    }

    private func startRecording() {
        if let m = Engine.missing { notify("Escriba", m); setup.show(); return }
        guard capture == nil, !starting else { return }
        starting = true
        let session = MeetingSession()
        let c = LiveCapture(session: session)
        c.onError = { [weak self] m in DispatchQueue.main.async { self?.notify("Grabación", m) } }
        c.onSystemAudioLost = { [weak self, weak c] in
            DispatchQueue.main.async {
                guard let self, let c, self.capture === c else { return }
                self.systemAudioLost = true
                // Desde aquí rigen las reglas de una reunión presencial: el silencio se cuenta de nuevo y el aviso que
                // prometía detenerse sola se quita (la pausa, si hay, sigue con su recordatorio).
                self.silence.keep(at: c.recorded)
                self.silenceState = .normal
                self.stopPendingAt = nil
                self.finalWarned = false
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["silencio-\(c.session.id)"])
                self.refreshPanel(c)
            }
        }
        Task { @MainActor in
            defer { self.starting = false }
            do {
                try await c.start()
                self.capture = c
                self.recordStart = Date()
                self.silence = SilenceWatch(askAfter: Config.silenceAskMinutes * 60, stopAfter: Config.autoStop ? Config.silenceStopMinutes * 60 : 0)
                self.silenceState = .normal
                self.silenceChimedAt = nil
                self.finalWarned = false
                self.stopPendingAt = nil
                self.pauseRemindedAt = nil
                self.systemAudioLost = false
                self.callSignal = CallSignal()
                self.ticks = 0
                self.othersSeen = nil
                // En modo común para que el reloj siga corriendo con el menú abierto.
                self.tick?.invalidate()
                let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.everySecond() }
                RunLoop.main.add(t, forMode: .common)
                self.tick = t
                if Config.showRecordingPanel { self.panel.show(clock: MeetingSession.clock(c.recorded)) }
                self.refreshIcon()
                if self.autotest, ProcessInfo.processInfo.environment["ESCRIBA_AUTOTEST_LLAMADA"] != nil { self.pretendCall(c) }
            } catch {
                try? FileManager.default.removeItem(at: session.dir)
                self.notify("No pude empezar a grabar", error.localizedDescription)
                if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
            }
        }
    }

    /// Solo para la prueba automática: una llamada que recién terminó (otra app tuvo el micrófono, los demás hablaron
    /// y al salir de la llamada la app soltó el micrófono).
    private func pretendCall(_ c: LiveCapture) {
        callSignal.observe([("us.zoom.xos", 1)], at: -60)
        callSignal.observe([("us.zoom.xos", 1)], at: -20)
        callSignal.othersSpoke(at: -15)
        callSignal.observe([], at: -10)
        let nada = URL(fileURLWithPath: "/dev/null")
        c.session.voice.heard(Segment(track: "mic", start: -20, end: -15, url: nada, voiced: 4))
        c.session.voice.heard(Segment(track: "sys", start: -14, end: -9, url: nada, voiced: 4))
        othersSeen = c.session.voice.snapshot.others
    }

    /// Mira qué apps tienen el micrófono abierto: si una de llamadas lo tiene un rato, la grabación es de una llamada;
    /// si después lo suelta, la llamada terminó. Los cambios quedan en el registro.
    private func checkCall(_ c: LiveCapture) {
        let before = (apps: callSignal.apps, ended: callSignal.endedAt)
        callSignal.observe(AudioDevices.inputProcesses().map { ($0.app, $0.devices.count) }, at: c.recorded)
        for app in callSignal.apps.subtracting(before.apps).sorted() { log("Grabación: es una llamada (\(app) tiene el micrófono abierto)") }
        if before.ended == nil, callSignal.endedAt != nil { log("Grabación: la llamada terminó (una app de llamada soltó el micrófono)") }
        if before.ended != nil, callSignal.endedAt == nil { log("Grabación: la llamada volvió a tomar el micrófono") }
    }

    /// `auto`: la detuvo Escriba porque la llamada terminó y nadie respondió el aviso.
    private func stopRecording(_ c: LiveCapture, auto: Bool = false) {
        guard capture === c else { return }
        // Si se detiene con el aviso de silencio puesto (o sola), el silencio del final no se guarda.
        var wantTrim = auto
        if case .asking = silenceState { wantTrim = true }
        let recordedAtStop = c.recorded
        let quietMinutes = Int((recordedAtStop - c.session.voice.snapshot.any) / 60)
        capture = nil
        tick?.invalidate()
        silenceState = .normal
        menu.cancelTracking()   // un menú abierto quedaría con opciones de una grabación que ya no existe
        clearSilenceNotices(c)
        panel.finish(auto: auto)
        let label = "Procesando reunión de las \(DateFormatter.localizedString(from: recordStart, dateStyle: .none, timeStyle: .short))…"
        processing.append(label)
        refreshIcon()
        busyDirs.insert(c.session.dir.lastPathComponent)
        if auto {
            notify("Detuve la grabación", "La llamada terminó: nadie hablaba hace \(Recorte.minutos(quietMinutes)). Guardo la reunión hasta la última voz y te aviso cuando esté transcrita.")
        }
        Task { @MainActor in
            await c.stop()
            let s = c.session
            // El corte se calcula después de cerrar las pistas: así cuenta también la frase que estaba en curso al detener.
            let trimAt = wantTrim ? Recorte.punto(lastVoice: s.voice.snapshot.any, recorded: recordedAtStop) : nil
            do {
                let doc = try await s.finalize(audioSources: [s.mic.archiveURL, s.sys.archiveURL], trimAt: trimAt)
                self.lastDoc = doc
                var body = doc.deletingPathExtension().lastPathComponent
                if let trimAt {
                    let quitado = Int((recordedAtStop - trimAt) / 60)
                    body += quitado >= 1 ? ". Quité unos \(Recorte.minutos(quitado)) sin voz del final." : ". Quité el silencio del final."
                }
                self.notify("Reunión lista", body, file: doc)
                if self.autotest { log("Autotest listo: \(doc.path)") }
            } catch {
                log("Falló el cierre de la reunión: \(error)")
                self.notify("No pude terminar la transcripción", "La grabación quedó guardada; usa Recuperar en el menú. \(error.localizedDescription)")
            }
            self.processing.removeAll { $0 == label }
            self.busyDirs.remove(s.dir.lastPathComponent)
            self.refreshIcon()
            if self.autotest { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) } }
        }
    }

    @objc private func togglePause() {
        guard let c = capture else { return }
        if c.isPaused { c.resume() } else { c.pause() }
        // Pausar o reanudar muestra que estás ahí: el aviso de silencio se va y el silencio se cuenta desde aquí.
        silence.keep(at: c.recorded)
        silenceState = .normal
        finalWarned = false
        stopPendingAt = nil
        pauseRemindedAt = nil
        clearSilenceNotices(c)
        refreshPanel(c)
        refreshIcon()
    }

    /// Respondió «Seguir» al aviso de silencio (en la cápsula, en el menú o en la notificación). Si estaba en pausa, reanuda.
    private func keepRecording() {
        guard let c = capture else { return }
        if c.isPaused { togglePause(); return }
        silence.keep(at: c.recorded)
        silenceState = .normal
        finalWarned = false
        stopPendingAt = nil
        clearSilenceNotices(c)
        log("Grabación: respondió que la reunión sigue (aviso de silencio)")
        refreshPanel(c)
    }

    private func everySecond() {
        guard let c = capture else { return }
        refreshIcon()
        panel.update(clock: MeetingSession.clock(c.recorded))
        ticks += 1
        if c.isPaused { checkPause(c); return }
        if ticks % 5 == 1 { checkCall(c) }
        checkSilence(c)
    }

    /// Si la reunión parece haber terminado: sonido, aviso en la cápsula y notificación con «Seguir grabando» y «Detener».
    /// Si sigue sin respuesta, vuelve a sonar cada 15 minutos y en el último minuto antes de detenerse sola.
    private func checkSilence(_ c: LiveCapture) {
        let v = c.session.voice.snapshot
        let r = c.recorded
        // Cada vez que hablan los demás, la señal anota qué apps de llamada tenían el micrófono en ese momento.
        if let o = v.others, o != othersSeen {
            othersSeen = o
            callSignal.othersSpoke(at: r)
        }
        // Solo es llamada si otra app tuvo el micrófono abierto; si no, rigen las reglas de una reunión presencial.
        let others = callSignal.confirmed && !systemAudioLost ? v.others : nil
        let recentVoice = c.session.voice.voiced(within: 120, at: r)
        let state = silence.update(recorded: r, lastVoice: v.any, lastOthers: others, recentVoice: recentVoice, callEnded: callSignal.endedAt)
        let before = silenceState
        if state != .stop { stopPendingAt = nil }
        switch state {
        case .stop:
            // Si alguien empezó a hablar justo antes (la frase todavía no se cierra), se espera a que termine y se vuelve
            // a ver, un minuto como máximo (si una pista dejó de recibir audio, su frase nunca se cerraría).
            if let open = v.openSince, stopPendingAt.map({ open <= $0 && r - $0 < 60 }) ?? true {
                if stopPendingAt == nil {
                    stopPendingAt = r
                    log("Grabación: tocaba detenerla, pero hay una frase en curso; espero que termine")
                }
                refreshPanel(c)
                return
            }
            silenceState = state
            log("Grabación: la llamada terminó y nadie respondió el aviso, la detengo sola")
            stopRecording(c, auto: true)
            return
        case .asking(let minutes, let others, let stopIn):
            silenceState = state
            var entering = true
            if case .asking = before { entering = false }
            // Suena al aparecer (si no sonó en los últimos 10 minutos) y cada 15 minutos sin respuesta. Si este aviso no va
            // a detener nada y en la sala se está conversando, no suena ni manda banner: queda en la cápsula.
            var chime = false
            if !(stopIn == nil && recentVoice >= SilenceWatch.sustainedTalk) {
                if let last = silenceChimedAt { chime = (entering && r - last >= 600) || r - last >= 900 } else { chime = true }
            }
            // Si la cuenta volvió a crecer (alguien habló), el aviso del último minuto se puede volver a dar.
            if let s = stopIn, s > 60 { finalWarned = false }
            var title = "Escriba sigue grabando"
            var body = (others ? "Nadie más habla hace \(Recorte.minutos(minutes))." : "Nadie habla hace \(Recorte.minutos(minutes)).") + " Si la reunión terminó, detén la grabación."
            if let s = stopIn {
                body += " Si nadie habla, se detiene sola en \(Recorte.minutos(max(1, (s + 59) / 60)))."
                if s <= 60, !finalWarned {
                    finalWarned = true
                    chime = true
                    title = "Escriba se detiene en un minuto"
                    body = "Nadie habla hace \(Recorte.minutos(minutes)). Si la reunión sigue, toca Seguir grabando."
                }
            }
            if chime {
                silenceChimedAt = r
                log("Grabación: aviso de silencio (\(others ? "los demás no hablan" : "no habla nadie") hace \(minutes) min\(stopIn.map { ", se detiene en \($0) s" } ?? ""))")
                if !autotest { NSSound(named: "Glass")?.play() }
                notify(title, body, category: "grabando", session: c.session.id, id: "silencio-\(c.session.id)")
            }
        case .normal:
            silenceState = state
            finalWarned = false
            if case .asking = before { clearSilenceNotices(c) }   // volvieron a hablar: el aviso ya no corre
        }
        refreshPanel(c)
    }

    /// Una pausa larga se recuerda: a los 3 minutos y después cada 10 (sonido, notificación con «Reanudar», latido lento).
    private func checkPause(_ c: LiveCapture) {
        let p = c.pausedFor
        if p >= 180, pauseRemindedAt.map({ p - $0 >= 600 }) ?? true {
            pauseRemindedAt = p
            log("Grabación: sigue en pausa hace \(Int(p / 60)) min, lo recuerdo")
            if !autotest { NSSound(named: "Glass")?.play() }
            notify("La grabación sigue en pausa", "Lleva \(Recorte.minutos(Int(p / 60))) en pausa. Si la reunión sigue, reanúdala.",
                   category: "pausa", session: c.session.id, id: "pausa-\(c.session.id)")
        }
        refreshPanel(c)
    }

    private func refreshPanel(_ c: LiveCapture) {
        if c.isPaused {
            let p = c.pausedFor
            panel.apply(.paused(minutes: p >= 180 ? Int(p / 60) : 0))
        } else if case .asking(let m, let o, let s) = silenceState {
            panel.apply(.silence(minutes: m, others: o, stopIn: s.map { max(1, ($0 + 59) / 60) }))
        } else {
            panel.apply(.recording(micOnly: systemAudioLost))
        }
    }

    /// Quita de la pantalla los avisos de silencio y de pausa de esa grabación, que ya no corren.
    private func clearSilenceNotices(_ c: LiveCapture) {
        let ids = ["silencio-\(c.session.id)", "pausa-\(c.session.id)"]
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    @objc private func toggleRecordingPanel() {
        let on = !Config.showRecordingPanel
        try? Config.update(["aviso_flotante": on])
        guard let c = capture else { return }
        if on {
            panel.show(clock: MeetingSession.clock(c.recorded))
            refreshPanel(c)
        } else {
            panel.hide()
        }
    }

    @objc private func toggleAutoStop() {
        let on = !Config.autoStop
        try? Config.update(["detener_sola": on])
        silence.stopAfter = on ? Config.silenceStopMinutes * 60 : 0
        // Al prenderlo no se detiene de golpe por un silencio que ya venía: cuenta desde ahora.
        if on, let c = capture { silence.keep(at: c.recorded) }
    }

    // MARK: Dictado traducido

    /// Abre Intérprete si está instalada; si no, la página para instalarla.
    @objc private func openInterprete() {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: LiveCapture.interpreterBundleID) {
            NSWorkspace.shared.openApplication(at: u, configuration: NSWorkspace.OpenConfiguration())
        } else if let web = URL(string: "https://gopointagency.com/interprete") {
            NSWorkspace.shared.open(web)
        }
    }

    @objc private func setDictationLanguage(_ sender: NSMenuItem) {
        try? Config.update(["dictado_idioma": Config.dictationLanguages[sender.tag].code])
    }

    private func recoverable() -> [URL] {
        let fm = FileManager.default
        let current = capture?.session.dir.lastPathComponent
        let dirs = (try? fm.contentsOfDirectory(at: Config.sessionsDir, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter { d in
            d.lastPathComponent != current && !busyDirs.contains(d.lastPathComponent)
                && (fm.fileExists(atPath: d.appendingPathComponent("mic.caf").path) || fm.fileExists(atPath: d.appendingPathComponent("sys.caf").path))
        }
    }

    @objc private func recover() {
        for d in recoverable() {
            let fm = FileManager.default
            var start = Date()
            if let data = try? Data(contentsOf: d.appendingPathComponent("meta.json")),
               let j = try? JSONSerialization.jsonObject(with: data) as? [String: String],
               let s = j["inicio"], let dt = ISO8601DateFormatter().date(from: s) { start = dt }
            // Se mueve a una carpeta aparte para que la sesión nueva no la pise.
            let moved = Config.appSupport.appendingPathComponent("recuperando-\(d.lastPathComponent)")
            try? fm.moveItem(at: d, to: moved)
            let mic2 = moved.appendingPathComponent("mic.caf"), sys2 = moved.appendingPathComponent("sys.caf")
            let label = "Recuperando grabación…"
            processing.append(label)
            refreshIcon()
            Task.detached {
                let session = MeetingSession(startDate: start, archive: false)
                session.feedFiles(mic: fm.fileExists(atPath: mic2.path) ? mic2 : nil, sys: fm.fileExists(atPath: sys2.path) ? sys2 : nil)
                do {
                    let doc = try await session.finalize(audioSources: [mic2, sys2])
                    try? fm.removeItem(at: moved)
                    await MainActor.run { self.lastDoc = doc; self.notify("Reunión recuperada", doc.lastPathComponent, file: doc) }
                } catch {
                    await MainActor.run { self.notify("No pude recuperar la grabación", error.localizedDescription) }
                }
                await MainActor.run { self.processing.removeAll { $0 == label }; self.refreshIcon() }
            }
        }
    }

    // MARK: Acciones

    @objc private func openLast() { if let d = lastDoc { NSWorkspace.shared.open(d) } }
    @objc private func openFolder() { NSWorkspace.shared.open(Config.outputFolder().url) }
    @objc private func openMicSettings() { openPrivacy("Privacy_Microphone") }
    @objc private func openAXSettings() { openPrivacy("Privacy_Accessibility") }
    @objc private func openScreenSettings() { CGRequestScreenCaptureAccess(); openPrivacy("Privacy_ScreenCapture") }
    @objc private func openSetup() { setup.show() }

    /// Sin un menú Editar, Cmd+V no pega en los campos de texto de una app de barra de menú.
    private func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Editar")
        edit.addItem(withTitle: "Deshacer", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cortar", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copiar", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Pegar", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Seleccionar todo", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(NSMenuItem())
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func openPrivacy(_ anchor: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(u) }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { notify("Escriba", "No pude cambiar el inicio automático: \(error.localizedDescription)") }
    }

    // MARK: Avisos

    /// `category` y `session`: para los botones de los avisos de silencio y de pausa, que solo actúan sobre esa grabación.
    /// `id`: el aviso nuevo reemplaza al anterior con el mismo id (no se acumulan banners del mismo tema).
    func notify(_ title: String, _ body: String, file: URL? = nil, category: String? = nil, session: String? = nil, id: String? = nil) {
        log("Aviso: \(title): \(body)")
        if ProcessInfo.processInfo.environment["ESCRIBA_SIN_AVISOS"] != nil { return }   // pruebas: solo al registro
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        var info: [String: String] = [:]
        if let file { info["path"] = file.path }
        if let session { info["sesion"] = session }
        c.userInfo = info
        if let category { c.categoryIdentifier = category }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id ?? UUID().uuidString, content: c, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        let category = response.notification.request.content.categoryIdentifier
        DispatchQueue.main.async {
            // Los botones solo actúan sobre la grabación del aviso (una notificación vieja no toca una grabación nueva).
            let current = (info["sesion"] as? String).flatMap { id in self.capture.flatMap { $0.session.id == id ? $0 : nil } }
            switch action {
            case "detener":
                if let c = current { log("Grabación: detenida desde la notificación"); self.stopRecording(c) }
            case "seguir":
                if current != nil { self.keepRecording() }
            case "reanudar":
                if let c = current, c.isPaused { self.togglePause() }
            default:
                if let p = info["path"] as? String {
                    NSWorkspace.shared.open(URL(fileURLWithPath: p))
                } else if current != nil, category == "grabando" || category == "pausa" {
                    // Tocar el aviso (lo más natural) abre el menú de Escriba con Seguir, Reanudar y Detener a mano.
                    self.item.button?.performClick(nil)
                }
            }
            done()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}
