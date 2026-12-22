import AppKit
import QuartzCore

/// Aviso flotante mientras se graba una reunión, para que no se te olvide que sigue andando.
/// Siempre a la vista (en todos los escritorios y sobre las apps a pantalla completa), con pausa y detener.
/// Se arrastra a donde quieras y recuerda el lugar. Nunca toma el teclado: el clic llega a los botones
/// sin sacar a la reunión del frente. Le pide a macOS no mostrarlo al compartir pantalla.
final class RecordingPanel: NSObject, NSWindowDelegate {
    enum Mode: Equatable {
        /// `micOnly`: se cortó el audio del Mac y solo se graba tu micrófono.
        case recording(micOnly: Bool)
        /// `minutes`: cuánto lleva en pausa, desde que conviene recordarlo (0 mientras tanto).
        case paused(minutes: Int)
        case confirmStop
        /// `stopIn`: minutos para detenerse sola, si corresponde.
        case silence(minutes: Int, others: Bool, stopIn: Int?)
        case done(auto: Bool)
    }

    var onPauseToggle: (() -> Void)?
    var onStop: (() -> Void)?
    var onKeep: (() -> Void)?
    var onRestart: (() -> Void)?

    /// El punto que dice «grabando» (sin texto encima, puede ser más brillante).
    static let red = NSColor(srgbRed: 1.00, green: 0.27, blue: 0.23, alpha: 1)
    /// El rojo de lo que lleva texto blanco encima: 4,9 a 1 de contraste.
    static let redStrong = NSColor(srgbRed: 0.86, green: 0.14, blue: 0.12, alpha: 1)
    static let amber = NSColor(srgbRed: 1.00, green: 0.75, blue: 0.20, alpha: 1)
    static let green = NSColor(srgbRed: 0.33, green: 0.82, blue: 0.47, alpha: 1)
    static let neutral = NSColor(white: 1, alpha: 0.14)
    static let height: CGFloat = 40

    private(set) var mode: Mode = .recording(micOnly: false)
    /// Lo que corresponde mostrar según la grabación, aunque en este momento se esté pidiendo confirmar.
    private var base: Mode = .recording(micOnly: false)
    private var panel: NSPanel?
    private var stack: NSStackView!
    private let background = PillBackground()
    private let dot = StatusDot()
    private let status = NSTextField(labelWithString: "")
    private let clock = NSTextField(labelWithString: "00:00")
    private let left = PillButton()
    private let right = PillButton()
    private var revert: Timer?
    private var pulseOff: DispatchWorkItem?
    private var hintOff: DispatchWorkItem?
    private var pendingHide: DispatchWorkItem?
    private var pendingSave: DispatchWorkItem?
    private var movingByCode = false
    /// Donde lo dejaste (o donde partió). Cada estado se acomoda desde ahí y, al volver al tamaño normal, vuelve a ese
    /// mismo lugar: si está pegado a un borde de la pantalla crece hacia el otro lado, sin irse corriendo.
    private var anchor: NSRect?
    /// En la confirmación crece hacia la izquierda desde su borde derecho: «Seguir» queda justo donde estaba «Detener».
    private var confirmMaxX: CGFloat?
    private var shown = 0
    private var hint = false
    private var clicksBlockedUntil: TimeInterval = 0
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    var isVisible: Bool { panel?.isVisible ?? false }

    func show(clock text: String) {
        pendingHide?.cancel()
        pendingHide = nil
        shown += 1
        let p = panel ?? build()
        clock.stringValue = text
        // La primera vez cuenta que se puede mover: por defecto queda arriba al centro, sobre las pestañas.
        hint = !(Config.settings["aviso_visto"] as? Bool ?? false)
        if hint {
            try? Config.update(["aviso_visto": true])
            let w = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hint = false
                if case .recording = self.mode { self.render(self.mode) }
            }
            hintOff = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: w)
        }
        base = .recording(micOnly: false)
        mode = .done(auto: false)   // para que el primer dibujo cuente como un cambio y lata al empezar
        render(.recording(micOnly: false))
        place(p)
        p.alphaValue = 0
        p.orderFrontRegardless()
        dot.restartPulse()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.2
            p.animator().alphaValue = 1
        }
        if observers.isEmpty {
            let nc = NotificationCenter.default, ws = NSWorkspace.shared.notificationCenter
            observers.append((nc, nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                self?.keepOnScreen()
            }))
            // Si se activa «Reducir movimiento» a mitad de la reunión, el punto deja de latir enseguida.
            observers.append((ws, ws.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.dot.restartPulse()
            }))
        }
        log("Aviso en pantalla en \(NSStringFromRect(p.frame))")
    }

    /// El reloj cambia cada segundo; si cambia de largo (al pasar la hora) se reacomoda sin moverse de su centro.
    func update(clock text: String) {
        guard clock.stringValue != text else { return }
        let grew = clock.stringValue.count != text.count
        clock.stringValue = text
        if grew { resize() }
    }

    /// Cambia a lo que corresponde según la grabación. Si está pidiendo confirmar, espera a que termine.
    func apply(_ m: Mode) {
        base = m
        guard isVisible else { return }
        switch mode {
        case .confirmStop, .done: return
        default: if mode != m { render(m) }
        }
    }

    /// La grabación se detuvo: muestra un momento que se va a transcribir y se esconde.
    func finish(auto: Bool) {
        guard isVisible else { return }
        render(.done(auto: auto))
        let w = DispatchWorkItem { [weak self] in self?.hide() }
        pendingHide = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (auto ? 12 : 2.5), execute: w)
    }

    func hide() {
        revert?.invalidate()
        revert = nil
        pulseOff?.cancel()
        pendingHide?.cancel()
        pendingHide = nil
        guard let p = panel, p.isVisible else { return }
        let n = shown
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.25
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // Si mientras se escondía empezó otra grabación, se queda.
            if self?.shown == n { p.orderOut(nil) }
        })
    }

    // MARK: Botones

    /// Un clic que llega justo después de que cambiaron los botones es el segundo de un doble clic: no cuenta.
    /// Así un doble clic en «Detener» no se salta la confirmación.
    private var clickAllowed: Bool { ProcessInfo.processInfo.systemUptime >= clicksBlockedUntil }

    @objc private func leftPressed() {
        guard clickAllowed else { return }
        switch mode {
        case .recording, .paused: onPauseToggle?()
        case .confirmStop: onStop?()
        case .silence: onKeep?()
        case .done: break
        }
    }

    @objc private func rightPressed() {
        guard clickAllowed else { return }
        switch mode {
        case .recording, .paused: render(.confirmStop)
        case .confirmStop: render(base)
        case .silence: onStop?()
        case .done(let auto): if auto { onRestart?() }
        }
    }

    // MARK: Dibujo

    private func render(_ m: Mode) {
        let previous = mode
        let titlesBefore = (left.isHidden ? "" : left.title) + "|" + (right.isHidden ? "" : right.title)
        revert?.invalidate()
        revert = nil
        pulseOff?.cancel()
        pulseOff = nil
        if m != .confirmStop { confirmMaxX = nil }
        mode = m
        left.isHidden = false
        right.isHidden = false
        clock.isHidden = false
        status.textColor = .white
        background.accent = nil
        dot.slow = false
        let stopTip = "Detener la grabación y transcribir la reunión"
        let stop = { self.right.configure(title: "Detener", symbol: "stop.fill", fill: Self.neutral, glyph: Self.red, tip: stopTip) }
        switch m {
        case .recording(let micOnly):
            dot.style = .dot(Self.red)
            // Late unos segundos al empezar o al reanudar, y después queda fijo: el movimiento se guarda para pedir atención.
            if case .recording = previous { dot.pulsing = false } else {
                dot.pulsing = true
                let w = DispatchWorkItem { [weak self] in
                    guard let self, case .recording = self.mode else { return }
                    self.dot.pulsing = false
                }
                pulseOff = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
            }
            if micOnly {
                status.stringValue = "Grabando solo tu micrófono"
                status.textColor = Self.amber
            } else {
                status.stringValue = hint ? "Grabando. Arrástrame si estorbo" : "Grabando"
            }
            left.configure(title: "", symbol: "pause.fill", fill: Self.neutral, tip: "Pausar la grabación")
            stop()
        case .paused(let minutes):
            dot.style = .pause(Self.amber)
            dot.slow = true
            dot.pulsing = minutes > 0   // recordatorio: lleva rato en pausa
            status.stringValue = minutes > 0 ? "En pausa hace \(Recorte.minutos(minutes))" : "En pausa"
            left.configure(title: "Reanudar", symbol: "play.fill", fill: NSColor(white: 1, alpha: 0.24), tip: "Seguir grabando")
            stop()
            background.accent = Self.amber.withAlphaComponent(0.55)
        case .confirmStop:
            // «Seguir» queda donde estaba «Detener» (mismo borde derecho, al menos el mismo ancho): un clic repetido
            // en el mismo lugar nunca detiene, y «Sí, detener» aparece a la izquierda, donde no había nada que tocar.
            let detenerWidth = right.frame.width
            confirmMaxX = panel?.frame.maxX
            dot.style = .dot(Self.red)
            dot.pulsing = false
            status.stringValue = "Detener y transcribir"
            clock.isHidden = true
            left.configure(title: "Sí, detener", symbol: "stop.fill", fill: Self.redStrong, tip: stopTip)
            right.configure(title: "Seguir", symbol: nil, fill: Self.neutral, tip: "No detener, seguir grabando", minWidth: detenerWidth)
            scheduleRevert()
        case .silence(let minutes, let others, let stopIn):
            dot.style = .dot(Self.red)   // sigue grabando: el punto sigue rojo
            dot.pulsing = true
            var text = (others ? "Nadie más habla hace " : "Nadie habla hace ") + Recorte.minutos(minutes)
            if let stopIn { text += " · se detiene en \(Recorte.minutos(stopIn))" }
            status.stringValue = text
            status.textColor = Self.amber
            left.configure(title: "Seguir", symbol: nil, fill: Self.neutral, tip: "La reunión sigue: seguir grabando")
            stop()
            background.accent = Self.amber
        case .done(let auto):
            dot.style = .check(Self.green)
            dot.pulsing = false
            status.stringValue = auto ? "Detuve la grabación: la llamada terminó" : "Listo. Te aviso cuando esté transcrita"
            clock.isHidden = true
            left.isHidden = true
            if auto {
                right.configure(title: "Grabar de nuevo", symbol: "record.circle", fill: Self.neutral, glyph: Self.red,
                                tip: "Si la reunión sigue, empieza otra grabación ahora")
            } else {
                right.isHidden = true
            }
        }
        let titlesAfter = (left.isHidden ? "" : left.title) + "|" + (right.isHidden ? "" : right.title)
        if titlesAfter != titlesBefore {
            clicksBlockedUntil = ProcessInfo.processInfo.systemUptime + max(0.35, NSEvent.doubleClickInterval)
        }
        stack.setCustomSpacing(clock.isHidden ? 14 : 8, after: status)
        stack.setCustomSpacing(12, after: clock)
        stack.edgeInsets.right = left.isHidden && right.isHidden ? 16 : 6
        dot.restartPulse()   // por si cambió la velocidad del latido sin dejar de latir
        resize()
    }

    /// La confirmación vuelve sola a lo de antes a los 6 s, pero no mientras tienes el puntero encima.
    private func scheduleRevert() {
        revert = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in
            guard let self, self.mode == .confirmStop else { return }
            if let p = self.panel, p.frame.contains(NSEvent.mouseLocation) { self.scheduleRevert() } else { self.render(self.base) }
        }
    }

    private func build() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: Self.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.sharingType = .none
        p.appearance = NSAppearance(named: .darkAqua)
        p.delegate = self

        status.font = .systemFont(ofSize: 13, weight: .semibold)
        status.textColor = .white
        status.lineBreakMode = .byTruncatingTail
        clock.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        clock.textColor = NSColor(white: 1, alpha: 0.72)
        left.target = self
        left.action = #selector(leftPressed)
        right.target = self
        right.action = #selector(rightPressed)

        let s = NSStackView(views: [dot, status, clock, left, right])
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = 8
        s.setCustomSpacing(8, after: dot)
        s.edgeInsets = NSEdgeInsets(top: 6, left: 15, bottom: 6, right: 6)
        s.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            s.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            s.topAnchor.constraint(equalTo: background.topAnchor),
            s.bottomAnchor.constraint(equalTo: background.bottomAnchor),
        ])
        stack = s
        p.contentView = background
        panel = p
        return p
    }

    /// Ajusta el ancho al contenido desde donde lo dejaste: crece hacia los dos lados, o hacia uno solo si está pegado
    /// a un borde de la pantalla (y en la confirmación, hacia la izquierda).
    private func resize() {
        guard let p = panel else { return }
        background.layoutSubtreeIfNeeded()
        let w = ceil(stack.fittingSize.width)
        let a = anchor ?? p.frame
        let sf = Self.nearestScreen(to: a)?.frame ?? a
        let x: CGFloat
        if let m = confirmMaxX { x = m - w }
        else if a.maxX >= sf.maxX - 12 { x = a.maxX - w }
        else if a.minX <= sf.minX + 12 { x = a.minX }
        else { x = a.midX - w / 2 }
        let f = NSRect(x: x.rounded(), y: a.maxY - Self.height, width: w, height: Self.height)
        setFrame(anchor != nil ? clamp(f) : f)
        p.invalidateShadow()
    }

    /// Donde lo dejaste la última vez (aunque sea sobre la barra de menú o el Dock); si no, arriba al centro
    /// de la pantalla en que estás trabajando.
    private func place(_ p: NSPanel) {
        let w = p.frame.width
        var f: NSRect?
        if let o = Config.recordingPanelOrigin {
            let r = NSRect(x: (o.x - w / 2).rounded(), y: o.y - Self.height, width: w, height: Self.height)
            // Se respeta aunque haya quedado un poco fuera del borde; si quedó lejos de toda pantalla (se desconectó), no.
            if let s = Self.nearestScreen(to: r), Self.distance(from: NSPoint(x: r.midX, y: r.midY), to: s.frame) <= 40 { f = r }
        }
        if f == nil, let vf = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            f = NSRect(x: (vf.midX - w / 2).rounded(), y: vf.maxY - Self.height - 10, width: w, height: Self.height)
        }
        if let f {
            let r = clamp(f)
            anchor = r
            setFrame(r)
        }
    }

    private func keepOnScreen() {
        guard let p = panel, p.isVisible else { return }
        if let a = anchor { anchor = clamp(a) }
        setFrame(clamp(p.frame))
    }

    private static func distance(from c: NSPoint, to f: NSRect) -> CGFloat {
        hypot(max(f.minX - c.x, 0, c.x - f.maxX), max(f.minY - c.y, 0, c.y - f.maxY))
    }

    /// La pantalla del rectángulo: la que contiene su centro o, si quedó fuera, la de borde más cercano
    /// (no la de centro más cercano: con una pantalla ancha arriba de otra, eso lo haría saltar de pantalla).
    private static func nearestScreen(to r: NSRect) -> NSScreen? {
        let c = NSPoint(x: r.midX, y: r.midY)
        return NSScreen.screens.min { distance(from: c, to: $0.frame) < distance(from: c, to: $1.frame) }
    }

    /// Que quede entero dentro de su pantalla (contando la franja de la barra de menú y la del Dock).
    private func clamp(_ f: NSRect) -> NSRect {
        guard let sf = Self.nearestScreen(to: f)?.frame else { return f }
        var r = f
        r.origin.x = min(max(r.minX, sf.minX + 4), sf.maxX - r.width - 4)
        r.origin.y = min(max(r.minY, sf.minY + 4), sf.maxY - r.height - 4)
        return r
    }

    private func setFrame(_ f: NSRect) {
        movingByCode = true
        panel?.setFrame(f, display: true)
        movingByCode = false
    }

    /// Lo moviste: se guarda el lugar (su centro y su borde de arriba), para la próxima grabación.
    func windowDidMove(_ notification: Notification) {
        guard !movingByCode, let p = panel else { return }
        let f = p.frame
        anchor = f
        pendingSave?.cancel()
        let w = DispatchWorkItem { try? Config.update(["aviso_posicion": "\(Int(f.midX)),\(Int(f.maxY))"]) }
        pendingSave = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    // MARK: Prueba visual

    /// Para revisar el diseño sin grabar: guarda una imagen de cada estado del aviso y de la barra de menú.
    static func renderSamples(to dir: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let r = RecordingPanel()
        let p = r.build()
        p.delegate = nil   // que la prueba no guarde una posición en los ajustes
        r.clock.stringValue = "1:12:34"
        var out: [URL] = []
        let modes: [(String, Mode)] = [
            ("01-grabando", .recording(micOnly: false)), ("02-pausa", .paused(minutes: 0)), ("03-pausa-recordatorio", .paused(minutes: 13)),
            ("04-confirmar", .confirmStop), ("05-silencio-llamada", .silence(minutes: 12, others: true, stopIn: 8)),
            ("06-silencio-presencial", .silence(minutes: 185, others: false, stopIn: nil)), ("07-solo-microfono", .recording(micOnly: true)),
            ("08-listo", .done(auto: false)), ("09-detenida-sola", .done(auto: true)),
        ]
        for (name, m) in modes {
            r.render(m)
            r.revert?.invalidate()
            let url = dir.appendingPathComponent("aviso-\(name).png")
            try composite(r.background, to: url)
            out.append(url)
        }
        let bars: [(String, NSImage)] = [
            ("10-barra-grabando", StatusPill.image(glyph: StatusPill.recordingGlyph, text: "12:34", paused: false)),
            ("11-barra-pausa", StatusPill.image(glyph: "pause.fill", text: "12:34", paused: true)),
            ("12-barra-dictando", StatusPill.image(glyph: "mic.fill", text: "EN 1:12:34", paused: false)),
            ("13-barra-dictando-en-pausa", StatusPill.image(glyph: "mic.fill", text: "12:34", paused: true)),
        ]
        for (name, img) in bars {
            let url = dir.appendingPathComponent("\(name).png")
            try compositeImage(img, to: url)
            out.append(url)
        }
        return out
    }

    /// La vista dibujada a 2x sobre un fondo claro y uno oscuro, como se vería encima de ventanas.
    private static func composite(_ v: NSView, to url: URL) throws {
        v.layoutSubtreeIfNeeded()
        let b = v.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(b.width * 2), pixelsHigh: Int(b.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw EscribaError.other("Sin imagen") }
        rep.size = b.size
        v.cacheDisplay(in: b, to: rep)
        let img = NSImage(size: b.size)
        img.addRepresentation(rep)
        try compositeImage(img, to: url)
    }

    private static func compositeImage(_ img: NSImage, to url: URL) throws {
        let pad: CGFloat = 20
        let s = NSSize(width: img.size.width + pad * 2, height: (img.size.height + pad * 2) * 2)
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(s.width * 2), pixelsHigh: Int(s.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw EscribaError.other("Sin imagen") }
        out.size = s
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        NSColor(white: 0.94, alpha: 1).setFill()
        NSRect(x: 0, y: s.height / 2, width: s.width, height: s.height / 2).fill()
        NSColor(white: 0.13, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: s.width, height: s.height / 2).fill()
        img.draw(in: NSRect(x: pad, y: s.height / 2 + pad, width: img.size.width, height: img.size.height))
        img.draw(in: NSRect(x: pad, y: pad, width: img.size.width, height: img.size.height))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = out.representation(using: .png, properties: [:]) else { throw EscribaError.other("Sin PNG") }
        try png.write(to: url)
    }
}

/// El fondo del aviso: una cápsula oscura con borde fino que se lee sobre cualquier ventana, clara u oscura.
final class PillBackground: NSView {
    var accent: NSColor? { didSet { needsDisplay = true } }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor(srgbRed: 0.075, green: 0.075, blue: 0.085, alpha: 0.95).setFill()
        path.fill()
        path.lineWidth = accent == nil ? 1 : 1.5
        (accent ?? NSColor(white: 1, alpha: 0.16)).setStroke()
        path.stroke()
    }
}

/// El punto de estado: rojo mientras graba, barras de pausa, o un visto al terminar.
final class StatusDot: NSView {
    enum Style: Equatable { case dot(NSColor), pause(NSColor), check(NSColor) }

    var style: Style = .dot(RecordingPanel.red) { didSet { needsDisplay = true } }
    var pulsing = false { didSet { if pulsing != oldValue { restartPulse() } } }
    /// Latido lento (recordatorio de pausa) en vez del normal.
    var slow = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) no se usa") }

    override var intrinsicContentSize: NSSize { NSSize(width: 12, height: 12) }
    override var mouseDownCanMoveWindow: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        switch style {
        case .dot(let c):
            c.setFill()
            NSBezierPath(ovalIn: r).fill()
        case .pause(let c):
            c.setFill()
            let w = (r.width * 0.32).rounded()
            NSBezierPath(roundedRect: NSRect(x: r.minX + 1, y: r.minY, width: w, height: r.height), xRadius: 1, yRadius: 1).fill()
            NSBezierPath(roundedRect: NSRect(x: r.maxX - 1 - w, y: r.minY, width: w, height: r.height), xRadius: 1, yRadius: 1).fill()
        case .check(let c):
            c.setStroke()
            let p = NSBezierPath()
            p.move(to: NSPoint(x: r.minX + 0.5, y: r.midY))
            p.line(to: NSPoint(x: r.minX + r.width * 0.4, y: r.minY + 1))
            p.line(to: NSPoint(x: r.maxX - 0.5, y: r.maxY - 1))
            p.lineWidth = 2
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            p.stroke()
        }
    }

    /// El latido. Sin animación si el Mac tiene activado «Reducir movimiento».
    func restartPulse() {
        guard let l = layer else { return }
        l.removeAnimation(forKey: "pulso")
        guard pulsing, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1.0
        a.toValue = slow ? 0.45 : 0.3
        a.duration = slow ? 1.6 : 0.8
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        l.add(a, forKey: "pulso")
    }
}

/// Botón del aviso. Responde al primer clic aunque Escriba no esté al frente.
final class PillButton: NSButton {
    private var fill = RecordingPanel.neutral
    private var strong = false
    private var hovering = false
    private var minWidth: CGFloat = 0
    private var area: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryPushIn)
        (cell as? NSButtonCell)?.highlightsBy = []
        imagePosition = .imageLeading
        imageHugsTitle = true
        focusRingType = .none
        contentTintColor = .white
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: 28).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) no se usa") }

    /// `glyph`: color del ícono si no es blanco (por ejemplo, el cuadrado rojo de detener sobre un botón neutro).
    /// `minWidth`: ancho mínimo (para que ocupe todo el lugar de otro botón).
    func configure(title: String, symbol: String?, fill: NSColor, glyph: NSColor? = nil, tip: String, minWidth: CGFloat = 0) {
        self.fill = fill
        self.minWidth = minWidth
        strong = fill == RecordingPanel.redStrong
        let img = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: tip) }?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .bold))
        img?.isTemplate = true
        image = img
        contentTintColor = glyph ?? .white
        // Un espacio fino entre el ícono y el texto: sin él quedan pegados («■Detener»).
        attributedTitle = NSAttributedString(string: img != nil && !title.isEmpty ? "\u{2009}" + title : title, attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
        ])
        imagePosition = title.isEmpty ? .imageOnly : (img == nil ? .noImage : .imageLeading)
        toolTip = tip
        setAccessibilityLabel(tip)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: max(minWidth, title.isEmpty ? 28 : ceil(s.width) + 20), height: 28)
    }

    /// Sin márgenes de alineación: el botón mide lo mismo por dentro y por fuera (si no, el de pausa sale ovalado).
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds
        var c = fill
        // Al pasar el puntero, el rojo se oscurece (aclararlo bajaría el contraste del texto) y el neutro se aclara.
        if isHighlighted { c = c.blended(withFraction: 0.3, of: .black) ?? c }
        else if hovering { c = strong ? (c.blended(withFraction: 0.12, of: .black) ?? c) : (c.blended(withFraction: 0.18, of: .white) ?? c) }
        c.setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        super.draw(dirtyRect)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
}

/// La píldora de la barra de menú mientras se graba: color lleno con el reloj, como el aviso de grabación de macOS.
/// Se lee igual sobre una barra clara u oscura (antes el reloj salía en negro, al lado del ícono, y no se notaba).
enum StatusPill {
    static let recordingGlyph = "circle.fill"

    static func image(glyph: String, text: String, paused: Bool) -> NSImage {
        let fill = paused ? RecordingPanel.amber : RecordingPanel.redStrong
        let ink = paused ? NSColor(white: 0.08, alpha: 1) : NSColor.white
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: ink]
        let ts = (text as NSString).size(withAttributes: attrs)
        let cfg = NSImage.SymbolConfiguration(pointSize: glyph == recordingGlyph ? 7 : 9, weight: .bold)
        let sym = NSImage(systemSymbolName: glyph, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        let ss = sym?.size ?? .zero
        let h: CGFloat = 18, padL: CGFloat = 7, gap: CGFloat = 4, padR: CGFloat = 8
        let w = ceil(padL + ss.width + gap + ts.width + padR)
        return NSImage(size: NSSize(width: w, height: h), flipped: false) { r in
            fill.setFill()
            NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2).fill()
            if let sym {
                sym.tinted(ink).draw(in: NSRect(x: padL, y: ((h - ss.height) / 2).rounded(), width: ss.width, height: ss.height))
            }
            (text as NSString).draw(at: NSPoint(x: padL + ss.width + gap, y: (h - ts.height) / 2), withAttributes: attrs)
            return true
        }
    }
}

extension NSImage {
    /// Un símbolo de plantilla pintado de un color.
    func tinted(_ c: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { r in
            self.draw(in: r)
            c.set()
            r.fill(using: .sourceAtop)
            return true
        }
    }
}
