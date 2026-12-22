import AVFoundation
import Foundation

/// Pruebas sin micrófono ni pantalla: pausa, aviso de silencio y recorte del final.
/// `Escriba --probar-pausa`, `Escriba --probar-silencio`.
enum Pruebas {
    private static var fallas = 0

    private static func check(_ ok: Bool, _ nombre: String, _ detalle: @autoclosure () -> String = "") {
        print("\(ok ? "OK   " : "FALLA") \(nombre)\(ok ? "" : "  (" + detalle() + ")")")
        if !ok { fallas += 1 }
    }

    private static func cerca(_ a: Double, _ b: Double, _ tolerancia: Double) -> Bool { abs(a - b) <= tolerancia }

    private static func carpetaTemporal(_ nombre: String) -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("escriba-\(nombre)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func fin() -> Int32 {
        print(fallas == 0 ? "Todo bien" : "\(fallas) fallaron")
        return fallas == 0 ? 0 : 1
    }

    /// Audio sintético a 16 kHz: un tono de 440 Hz (cuenta como voz) dentro de los tramos dados y silencio en lo demás.
    private static func audio(desde t: Double, segundos: Double, tonos: [(Double, Double)]) -> [Float] {
        let n = Int(kSR * segundos)
        var s = [Float](repeating: 0, count: n)
        for k in 0..<n {
            let tau = t + Double(k) / kSR
            if tonos.contains(where: { tau >= $0.0 && tau < $0.1 }) { s[k] = Float(0.3 * sin(2 * .pi * 440 * tau)) }
        }
        return s
    }

    private static func describir(_ frases: [Segment]) -> String {
        frases.map { String(format: "%.2f-%.2f voz %.2f", $0.start, $0.end, $0.voiced) }.joined(separator: " | ")
    }

    // MARK: Pausa

    static func pausa() -> Int32 {
        fallas = 0
        func ver(_ r: (time: Double, pauses: Int)?) -> String { r.map { String(format: "%.2f/%d", $0.time, $0.pauses) } ?? "en pausa" }

        print("— Reloj de pausas")
        let c = PauseClock()
        check(ver(c.map(5)) == "5.00/0", "antes de pausar, el tiempo no cambia", ver(c.map(5)))
        c.pause(at: 10)
        check(c.isPaused, "queda en pausa")
        check(ver(c.map(9.9)) == "9.90/0", "lo capturado justo antes de pausar se guarda", ver(c.map(9.9)))
        check(ver(c.map(10)) == "en pausa", "lo capturado en pausa se descarta", ver(c.map(10)))
        check(cerca(c.pausedTotal(at: 12), 2, 1e-9), "lleva 2 s en pausa", "\(c.pausedTotal(at: 12))")
        check(cerca(c.openFor(at: 13) ?? -1, 3, 1e-9), "la pausa en curso lleva 3 s", "\(String(describing: c.openFor(at: 13)))")
        c.resume(at: 16)
        check(!c.isPaused && c.openFor(at: 20) == nil, "se reanuda")
        check(ver(c.map(12)) == "en pausa", "lo de la pausa se descarta aunque llegue tarde", ver(c.map(12)))
        check(ver(c.map(16)) == "10.00/1", "al reanudar sigue donde quedó", ver(c.map(16)))
        check(ver(c.map(20)) == "14.00/1", "después de la pausa todo se corre 6 s", ver(c.map(20)))
        check(cerca(c.pausedTotal(at: 20), 6, 1e-9), "6 s en pausa en total", "\(c.pausedTotal(at: 20))")
        c.pause(at: 30)
        c.resume(at: 31)
        check(ver(c.map(31.5)) == "24.50/2", "una segunda pausa se suma", ver(c.map(31.5)))
        check(cerca(c.pausedTotal(at: 40), 7, 1e-9), "7 s en pausa en total", "\(c.pausedTotal(at: 40))")
        c.resume(at: 50)
        check(cerca(c.pausedTotal(at: 60), 7, 1e-9), "reanudar sin estar en pausa no cambia nada", "\(c.pausedTotal(at: 60))")

        print("— Una pista grabando 30 s con una pausa del segundo 10 al 16")
        // Voz en 2-5, 8-12 (la pausa la corta en el 10) y 20-23. Lo de 10-12 cae en la pausa y no debe quedar.
        let dir = carpetaTemporal("prueba-pausa")
        defer { try? FileManager.default.removeItem(at: dir) }
        var frases: [Segment] = []
        let pista = TrackProcessor(track: "sys", dir: dir, archive: true, firstChannelOnly: false) { frases.append($0) }
        let reloj = PauseClock()
        let tonos: [(Double, Double)] = [(2, 5), (8, 12), (20, 23)]
        for i in 0..<300 {
            let t = Double(i) / 10
            if i == 100 { reloj.pause(at: 10) }
            if i == 160 { reloj.resume(at: 16) }
            guard let b = makeBuffer(audio(desde: t, segundos: 0.1, tonos: tonos)) else { continue }
            LiveCapture.deliver(b, at: t, wall: t + 0.05, to: pista, pauses: reloj)
        }
        let antes = pista.position
        reloj.pause(at: 30)
        if let b = makeBuffer(audio(desde: 30.5, segundos: 0.1, tonos: [(30, 31)])) {
            LiveCapture.deliver(b, at: 30.5, wall: 30.55, to: pista, pauses: reloj)
        }
        check(pista.position == antes, "en pausa no se agrega nada a la pista", "\(pista.position - antes) muestras")
        pista.flush()
        if let f = try? AVAudioFile(forReading: dir.appendingPathComponent("sys.caf")) {
            let dur = Double(f.length) / f.fileFormat.sampleRate
            check(cerca(dur, 24, 0.05), "el audio guardado dura 24 s (30 menos 6 de pausa), sin hueco", String(format: "%.2f s", dur))
        } else {
            check(false, "se guardó el audio de la pista")
        }
        let resumen = describir(frases)
        check(frases.count == 3, "quedan 3 frases: la de la pausa no entra", resumen)
        if frases.count == 3 {
            check(cerca(frases[0].start, 1.7, 0.1) && cerca(frases[0].end, 5.3, 0.1), "primera frase en su lugar", resumen)
            check(cerca(frases[1].start, 7.7, 0.1) && cerca(frases[1].end, 10.0, 0.1) && cerca(frases[1].voiced, 2, 0.1),
                  "la frase que se cortó al pausar se cierra con lo dicho antes de pausar", resumen)
            check(cerca(frases[2].start, 13.7, 0.1) && cerca(frases[2].end, 17.3, 0.1),
                  "lo dicho en el segundo 20 queda en el 14 de la grabación", resumen)
        }
        check(pista.pausesSeen == 1, "la pista vio una pausa", "\(pista.pausesSeen)")

        print("— Una pista con el reloj 30 s atrasado y una pausa del segundo 100 al 106 (hora del equipo)")
        // La pausa se decide con el reloj ya corregido: la voz de 101-103 (en la pausa) no queda; la de 120 queda en el 114.
        let dir2 = carpetaTemporal("prueba-reloj")
        defer { try? FileManager.default.removeItem(at: dir2) }
        var frases2: [Segment] = []
        let pista2 = TrackProcessor(track: "sys", dir: dir2, archive: false, firstChannelOnly: false) { frases2.append($0) }
        let reloj2 = PauseClock()
        for i in 900..<1400 {
            let hora = Double(i) / 10
            if i == 1000 { reloj2.pause(at: 100) }
            if i == 1060 { reloj2.resume(at: 106) }
            guard let b = makeBuffer(audio(desde: hora, segundos: 0.1, tonos: [(101, 103), (120, 123)])) else { continue }
            LiveCapture.deliver(b, at: hora - 30, wall: hora + 0.05, to: pista2, pauses: reloj2)
        }
        pista2.flush()
        let resumen2 = describir(frases2)
        check(frases2.count == 1 && cerca(frases2.first?.start ?? 0, 113.75, 0.15),
              "con el reloj corregido la pausa también corta esa pista: solo queda la voz del 120, en el 114", resumen2)

        print("— Recorte del final")
        check(Recorte.punto(lastVoice: 600, recorded: 680) == nil, "con poco silencio al final (80 s) no se recorta")
        check(Recorte.punto(lastVoice: 600, recorded: 700) == 660, "con 100 s de silencio se quitan los últimos 40")
        check(Recorte.punto(lastVoice: 600, recorded: 2000) == 660, "con mucho silencio, se corta un minuto después de la última voz")
        let utts = [Utterance(track: "mic", start: 1040, end: 1094, text: "una frase larga"),
                    Utterance(track: "sys", start: 1050, end: 1050.6, text: "Sí."),
                    Utterance(track: "sys", start: 1500, end: 1501, text: "Gracias.")]
        let (kept, limit) = Recorte.aplicar(utts, cut: 1060)
        check(kept.count == 2, "las frases que empiezan antes del corte se quedan; la suelta del final sale", "\(kept.count)")
        check(limit == 1094, "el audio llega hasta donde termina la frase larga, aunque otra haya empezado después", "\(String(describing: limit))")
        let (todas, sinLimite) = Recorte.aplicar(utts, cut: nil)
        check(todas.count == 3 && sinLimite == nil, "sin recorte no se toca nada")
        check(Recorte.minutos(12) == "12 min" && Recorte.minutos(185) == "3 h 5 min" && Recorte.minutos(120) == "2 h", "los minutos largos se dicen en horas")

        print("— Recorte al mezclar el audio")
        let mic = dir.appendingPathComponent("mic-prueba.wav"), sys = dir.appendingPathComponent("sys-prueba.wav")
        let salida = dir.appendingPathComponent("mezcla.m4a")
        do {
            try writeWAV(audio(desde: 0, segundos: 30, tonos: [(0, 30)]), to: mic)
            try writeWAV(audio(desde: 0, segundos: 30, tonos: []), to: sys)
            try mixToM4A([mic, sys], to: salida, maxSeconds: 12)
            let f = try AVAudioFile(forReading: salida)
            let dur = Double(f.length) / f.fileFormat.sampleRate
            check(cerca(dur, 12, 0.1), "con recorte en 12 s, el .m4a dura 12 s", String(format: "%.2f s", dur))
            try mixToM4A([mic, sys], to: salida)
            let g = try AVAudioFile(forReading: salida)
            let dur2 = Double(g.length) / g.fileFormat.sampleRate
            check(cerca(dur2, 30, 0.1), "sin recorte, el .m4a dura los 30 s", String(format: "%.2f s", dur2))
        } catch {
            check(false, "mezcla de prueba", error.localizedDescription)
        }
        return fin()
    }

    // MARK: Silencio

    /// Dos pistas con el detector de voz real (un tono donde hay voz), de a un segundo. Devuelve lo que registró.
    private static func escena(segundos total: Double, mic: [(Double, Double)], sys: [(Double, Double)]) -> VoiceLog {
        let dir = carpetaTemporal("escena")
        defer { try? FileManager.default.removeItem(at: dir) }
        let v = VoiceLog()
        let pm = TrackProcessor(track: "mic", dir: dir, archive: false, firstChannelOnly: true) { v.heard($0) }
        let ps = TrackProcessor(track: "sys", dir: dir, archive: false, firstChannelOnly: false) { v.heard($0) }
        pm.onOpenVoice = { v.setOpen("mic", since: $0) }
        ps.onOpenVoice = { v.setOpen("sys", since: $0) }
        var t = 0.0
        while t < total {
            pm.append(audio(desde: t, segundos: 1, tonos: mic.filter { $0.1 > t && $0.0 < t + 1 }))
            ps.append(audio(desde: t, segundos: 1, tonos: sys.filter { $0.1 > t && $0.0 < t + 1 }))
            t += 1
        }
        pm.flush()
        ps.flush()
        return v
    }

    static func silencio() -> Int32 {
        fallas = 0
        // `fin`: cuándo la app de la llamada soltó el micrófono (por defecto, al principio: la llamada ya terminó).
        func up(_ w: inout SilenceWatch, _ r: Double, _ voz: Double, _ otros: Double?, rv: Double = 0, fin: Double? = 0) -> SilenceWatch.State {
            w.update(recorded: r, lastVoice: voz, lastOthers: otros, recentVoice: rv, callEnded: fin)
        }

        print("— Llamada que termina (aviso a los 10 min, detener a los 20)")
        var a = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&a, 590, 0, nil) == .normal, "recién empieza y nadie habla: todavía nada")
        check(up(&a, 650, 100, 100) == .normal, "9 min sin los demás: todavía nada")
        check(up(&a, 700, 100, 100) == .asking(minutes: 10, others: true, stopIn: 600), "a los 10 min sin nadie avisa, y dice en cuánto se detiene",
              "\(up(&a, 700, 100, 100))")
        check(up(&a, 1299, 100, 100) == .asking(minutes: 19, others: true, stopIn: 1), "a los 19 min y 59 s queda un segundo")
        check(up(&a, 1300, 100, 100) == .stop, "20 min sin nadie y sin respuesta: se detiene sola")

        print("— Voces después del aviso")
        var c2 = SilenceWatch(askAfter: 600, stopAfter: 1200)
        _ = up(&c2, 700, 100, 100)
        check(up(&c2, 760, 720, 100, rv: 1.5) == .asking(minutes: 11, others: true, stopIn: 1160),
              "una voz suelta (una tos, un «ya») después del aviso solo reinicia la cuenta", "\(up(&c2, 760, 720, 100, rv: 1.5))")
        check(up(&c2, 1919, 720, 100) == .asking(minutes: 30, others: true, stopIn: 1), "y la cuenta sigue desde esa voz")
        check(up(&c2, 1920, 720, 100) == .stop, "20 min después de esa voz, sin nadie, se detiene sola")
        var c5 = SilenceWatch(askAfter: 600, stopAfter: 1200)
        _ = up(&c5, 700, 100, 100)
        check(up(&c5, 790, 785, 100, rv: 40) == .asking(minutes: 11, others: true, stopIn: nil),
              "una conversación sostenida con el aviso puesto desarma la detención: sigue avisando", "\(up(&c5, 790, 785, 100, rv: 40))")
        c5.keep(at: 1000)
        check(up(&c5, 1600, 785, 100) == .asking(minutes: 25, others: true, stopIn: 600), "después de «Seguir», el próximo aviso vuelve a poder detenerse sola",
              "\(up(&c5, 1600, 785, 100))")
        check(up(&c5, 2200, 785, 100) == .stop, "y se detiene 20 min después de «Seguir» si nadie habla")
        var c3 = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&c3, 2000, 760, 100) == .asking(minutes: 31, others: true, stopIn: nil),
              "si alguien siguió hablando más de 10 min después de los demás, solo avisa", "\(up(&c3, 2000, 760, 100))")

        print("— Mientras tú hablas")
        var b = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&b, 1300, 1250, 100, rv: 30) == .normal, "presentas y los demás escuchan: no te interrumpe", "\(up(&b, 1300, 1250, 100, rv: 30))")
        check(up(&b, 1600, 1590, 100, rv: 30) == .asking(minutes: 25, others: true, stopIn: nil),
              "si los demás llevan 25 min callados pregunta aunque sigas hablando, pero no se detiene sola", "\(up(&b, 1600, 1590, 100, rv: 30))")
        check(up(&b, 1610, 1605, 100, rv: 30) == .asking(minutes: 25, others: true, stopIn: nil), "tu voz no borra el aviso")
        check(up(&b, 1620, 1615, 1615, rv: 30) == .normal, "cuando los demás vuelven a hablar, el aviso se va")

        print("— Reunión presencial")
        var d = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&d, 700, 100, nil) == .asking(minutes: 10, others: false, stopIn: nil), "a los 10 min sin voz, avisa")
        check(up(&d, 720, 715, nil, rv: 1.5) == .asking(minutes: 10, others: false, stopIn: nil), "un ruido suelto no borra el aviso",
              "\(up(&d, 720, 715, nil, rv: 1.5))")
        check(up(&d, 760, 755, nil, rv: 12) == .normal, "cuando vuelven a hablar de verdad, el aviso se va")
        var d2 = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&d2, 50_000, 100, nil) == .asking(minutes: 831, others: false, stopIn: nil), "nunca se detiene sola")

        print("— Responder y ajustes")
        var e = SilenceWatch(askAfter: 600, stopAfter: 1200)
        _ = up(&e, 700, 100, 100)
        e.keep(at: 700)
        check(up(&e, 800, 100, 100) == .normal, "respondió «Seguir»: el aviso se va")
        check(up(&e, 1300, 100, 100) == .asking(minutes: 20, others: true, stopIn: 600), "10 min después de «Seguir», vuelve a avisar", "\(up(&e, 1300, 100, 100))")
        check(up(&e, 1900, 100, 100) == .stop, "20 min después de «Seguir» sin nadie, se detiene sola")
        var g = SilenceWatch(askAfter: 600, stopAfter: 0)
        check(up(&g, 99_999, 0, 0) == .asking(minutes: 1666, others: true, stopIn: nil), "con «Detener sola» apagado, solo avisa")
        var h = SilenceWatch(askAfter: 0, stopAfter: 1200)
        check(up(&h, 99_999, 0, 0) == .normal, "con el aviso apagado no hace nada")
        var i = SilenceWatch(askAfter: 600, stopAfter: 300)
        check(up(&i, 99_999, 0, 0) == .asking(minutes: 1666, others: true, stopIn: nil), "si detener viene antes que el aviso, no se detiene sola")

        print("— Llamada que sigue abierta o que terminó tarde")
        var x = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&x, 1300, 100, 100, fin: nil) == .asking(minutes: 20, others: true, stopIn: nil),
              "si la app de la llamada sigue con el micrófono (no saliste de la llamada), solo avisa", "\(up(&x, 1300, 100, 100, fin: nil))")
        check(up(&x, 5000, 100, 100, fin: nil) != .stop, "y nunca se detiene sola mientras la llamada siga abierta")
        check(up(&x, 5050, 100, 100, fin: 5000) == .asking(minutes: 82, others: true, stopIn: 70),
              "cuando sales de la llamada, espera dos minutos desde ahí", "\(up(&x, 5050, 100, 100, fin: 5000))")
        check(up(&x, 5120, 100, 100, fin: 5000) == .stop, "y entonces se detiene sola")
        var k = SilenceWatch(askAfter: 600, stopAfter: 1200)
        _ = up(&k, 700, 100, 100)
        k.stopAfter = 0
        check(up(&k, 1300, 100, 100) == .asking(minutes: 20, others: true, stopIn: nil) && up(&k, 9000, 100, 100) != .stop,
              "si apagas «Detener sola» con la cuenta a la vista, ya no se detiene", "\(up(&k, 1300, 100, 100))")
        var m = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&m, 700, 100, nil) == .asking(minutes: 10, others: false, stopIn: nil), "esperando a un cliente atrasado (sin voz de los demás) avisa como presencial")
        check(up(&m, 760, 755, 755) == .normal, "cuando llega el cliente y hablan, el aviso se va", "\(up(&m, 760, 755, 755))")
        check(up(&m, 1355, 755, 755, fin: 800) == .asking(minutes: 10, others: true, stopIn: 600), "y al terminar la llamada vuelve a avisar como llamada",
              "\(up(&m, 1355, 755, 755, fin: 800))")
        check(up(&m, 1955, 755, 755, fin: 800) == .stop, "y se detiene sola")

        print("— Cuándo es una llamada (otra app con el micrófono abierto)")
        let chrome = "com.google.Chrome.helper", discord = "com.hnc.Discord.helper.Renderer", zoom = "us.zoom.xos"
        var s1 = CallSignal()
        for t in stride(from: 0.0, through: 25, by: 5) { s1.observe([(chrome, 1)], at: t) }
        check(!s1.confirmed, "Meet en Chrome con el micrófono 25 s: todavía no")
        s1.observe([(chrome, 1)], at: 30)
        check(s1.apps == [chrome] && s1.endedAt == nil, "a los 30 s seguidos es una llamada, y sigue abierta", "\(s1.apps)")
        s1.othersSpoke(at: 300)
        s1.observe([], at: 600)
        check(s1.confirmed && s1.endedAt == 600, "al salir de la llamada la app suelta el micrófono: la llamada terminó (y sigue marcada como llamada)",
              "\(String(describing: s1.endedAt))")
        s1.observe([(chrome, 1)], at: 610)
        check(s1.endedAt == nil, "si vuelve a tomar el micrófono, la llamada sigue")
        var s4 = CallSignal()
        for t in stride(from: 0.0, through: 900, by: 5) {
            s4.observe([(discord, 1)], at: t)
            if t == 400 { s4.othersSpoke(at: t) }
        }
        check(s4.confirmed && s4.endedAt == nil, "Discord quieto en un canal marca llamada, pero nunca dice que terminó: solo se avisa")
        var s5 = CallSignal()
        for t in stride(from: 0.0, through: 300, by: 5) {
            s5.observe([(discord, 1), (zoom, 1)], at: t)
            if t == 200 { s5.othersSpoke(at: t) }
        }
        s5.observe([(discord, 1)], at: 305)
        check(s5.endedAt == 305, "con Discord abierto, salir de Zoom igual cuenta como fin de la llamada", "\(String(describing: s5.endedAt))")
        var s6 = CallSignal()
        for t in stride(from: 0.0, through: 40, by: 5) { s6.observe([("com.anthropic.claudefordesktop", 1)], at: t) }
        for t in stride(from: 45.0, through: 3000, by: 5) {
            s6.observe([(chrome, 1)], at: t)
            if t == 1200 { s6.othersSpoke(at: t) }
        }
        check(s6.endedAt == nil, "una app que tuvo el micrófono al principio y lo soltó no termina la llamada que sigue abierta",
              "\(String(describing: s6.endedAt))")
        var s7 = CallSignal()
        for t in stride(from: 0.0, through: 600, by: 5) { s7.observe([(discord, 1)], at: t) }
        for t in stride(from: 605.0, through: 2400, by: 5) {
            s7.observe([], at: t)
            if t == 1200 { s7.othersSpoke(at: t) }
        }
        check(s7.endedAt == nil, "si saliste de Discord antes de que sonara un video, eso no cuenta como fin de una llamada",
              "\(String(describing: s7.endedAt))")
        var s2 = CallSignal()
        for t in stride(from: 0.0, through: 15, by: 5) { s2.observe([("com.superduper.superwhisper", 1)], at: t) }
        s2.observe([], at: 20)
        for t in stride(from: 25.0, through: 45, by: 5) { s2.observe([("com.superduper.superwhisper", 1)], at: t) }
        check(!s2.confirmed, "dictados cortos de otra app no la vuelven llamada")
        var s3 = CallSignal()
        let propias: [(app: String, devices: Int)] = [("com.gopoint.escriba", 1), ("com.gopoint.interprete", 1), ("com.apple.replayd", 0),
                                                      ("com.apple.MediaRemoteUIService", 0), ("com.apple.Sound-Settings.extension", 1),
                                                      ("com.apple.corespeechd", 1), ("?", 1), ("", 1)]
        for t in stride(from: 0.0, through: 300, by: 5) { s3.observe(propias, at: t) }
        check(!s3.confirmed, "Escriba, Intérprete, la captura de pantalla, Ajustes, Siri y procesos sin nombre no cuentan")
        check(["com.apple.FaceTime", "com.apple.avconferenced", "com.apple.WebKit.GPU", "net.whatsapp.WhatsApp", zoom].allSatisfy { CallSignal.counts($0, devices: 1) },
              "FaceTime, Safari (WebKit), WhatsApp y Zoom sí cuentan")
        check(!CallSignal.counts("net.whatsapp.WhatsApp", devices: 0), "una app sin dispositivo de entrada no cuenta")

        print("— Qué cuenta como voz")
        let dir = carpetaTemporal("prueba-silencio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let voces = VoiceLog()
        var frases: [Segment] = []
        let pista = TrackProcessor(track: "sys", dir: dir, archive: false, firstChannelOnly: false) { frases.append($0); voces.heard($0) }
        // Un «ding» de 0,4 s en el segundo 2 y 3 s de voz en el 10.
        pista.append(audio(desde: 0, segundos: 20, tonos: [(2, 2.4), (10, 13)]))
        pista.flush()
        let resumen = describir(frases)
        check(frases.count == 2, "el ding y la voz se cortan como dos frases", resumen)
        check(cerca(voces.snapshot.any, 13.3, 0.1) && cerca(voces.snapshot.others ?? -1, 13.3, 0.1), "la última voz (de los demás) termina en el 13,3",
              "\(voces.snapshot) · \(resumen)")
        let ding = VoiceLog()
        if let primero = frases.first { ding.heard(primero) }
        check(ding.snapshot.any == 0 && ding.snapshot.others == nil, "un sonido de menos de 1 s (un aviso de Slack) no cuenta como voz", "\(ding.snapshot)")
        let u = dir
        let musica = VoiceLog()
        musica.heard(Segment(track: "sys", start: 0, end: 55, url: u, voiced: 54))
        check(musica.snapshot.any == 0, "un sonido parejo de 55 s sin una pausa (música, ventilador) no cuenta como voz", "\(musica.snapshot)")
        let monologo = VoiceLog()
        monologo.heard(Segment(track: "mic", start: 0, end: 30, url: u, voiced: 22))
        check(monologo.snapshot.any == 30 && monologo.snapshot.others == nil, "alguien hablando 30 s seguidos sí cuenta (y es tu micrófono, no los demás)",
              "\(monologo.snapshot)")
        let dictado = VoiceLog()
        dictado.dictationBegan(at: 100)
        dictado.dictationEnded(at: 110)
        dictado.heard(Segment(track: "mic", start: 99.5, end: 111, url: u, voiced: 8))
        check(dictado.snapshot.any == 0, "tu dictado con ⌥ no cuenta como voz de la reunión", "\(dictado.snapshot)")
        dictado.heard(Segment(track: "mic", start: 130, end: 135, url: u, voiced: 4))
        check(dictado.snapshot.any == 135, "lo que dices fuera del dictado sí cuenta", "\(dictado.snapshot)")
        dictado.dictationBegan(at: 200)
        dictado.heard(Segment(track: "mic", start: 199.5, end: 204, url: u, voiced: 4))
        check(dictado.snapshot.any == 135, "tampoco cuenta lo de un dictado que todavía no termina", "\(dictado.snapshot)")
        dictado.heard(Segment(track: "sys", start: 199, end: 205, url: u, voiced: 5))
        check(dictado.snapshot.any == 205, "lo que dicen los demás mientras dictas sí cuenta", "\(dictado.snapshot)")
        check(dictado.voiced(within: 120, at: 210) == 9, "voz de los últimos 2 minutos: suma lo que cuenta y deja fuera los dictados",
              "\(dictado.voiced(within: 120, at: 210))")

        print("— Frase en curso")
        let abierta = VoiceLog()
        let pa = TrackProcessor(track: "mic", dir: dir, archive: false, firstChannelOnly: true) { abierta.heard($0) }
        pa.onOpenVoice = { abierta.setOpen("mic", since: $0) }
        pa.append(audio(desde: 0, segundos: 4, tonos: [(1, 4)]))
        check(cerca(abierta.snapshot.openSince ?? -1, 0.7, 0.1), "con un segundo de voz ya se sabe que alguien está hablando, aunque la frase no se cierre",
              "\(String(describing: abierta.snapshot.openSince))")
        pa.append(audio(desde: 4, segundos: 2, tonos: []))
        check(abierta.snapshot.openSince == nil && cerca(abierta.snapshot.any, 4.3, 0.1), "al cerrarse la frase, cuenta como voz y deja de estar abierta",
              "\(abierta.snapshot)")

        print("— Escenas con el detector de voz real")
        // Llamada de 8 minutos (otra app con el micrófono): tú 5 s, los demás 5 s, por turnos; después, silencio.
        var micL: [(Double, Double)] = [], sysL: [(Double, Double)] = []
        for k in 0..<40 { let t = Double(k) * 12; micL.append((t, t + 5)); sysL.append((t + 6, t + 11)) }
        let llamada = escena(segundos: 490, mic: micL, sys: sysL)
        let sl = llamada.snapshot
        check(cerca(sl.any, 479.3, 0.2) && cerca(sl.others ?? -1, 479.3, 0.2), "la última voz de la llamada queda donde termina", "\(sl)")
        var wl = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&wl, sl.any + 600, sl.any, sl.others) == .asking(minutes: 10, others: true, stopIn: 600), "a los 10 min de silencio, avisa",
              "\(up(&wl, sl.any + 600, sl.any, sl.others))")
        check(up(&wl, sl.any + 1200, sl.any, sl.others) == .stop, "si nadie responde y sigue el silencio, se detiene sola a los 20")
        // Taller presencial con dos videos de un minuto, comentarios encima y un recreo justo después: sin app de llamada.
        var sala: [(Double, Double)] = [], videos: [(Double, Double)] = []
        var t = 0.0
        while t < 480 {
            if !(t + 6 > 120 && t < 180) && !(t + 6 > 420 && t < 480) { sala.append((t, t + 6)) }
            t += 8
        }
        sala += [(140, 143), (160, 163), (440, 443), (460, 463)]
        for base in [120.0, 420.0] { var v = base; while v < base + 60 { videos.append((v, v + 4)); v += 5 } }
        let taller = escena(segundos: 485, mic: sala, sys: videos).snapshot
        var wt = SilenceWatch(askAfter: 600, stopAfter: 1200)
        check(up(&wt, taller.any + 1300, taller.any, nil) == .asking(minutes: 21, others: false, stopIn: nil),
              "un recreo de 20 min en un taller con videos (ninguna app con el micrófono) solo avisa: nunca se detiene sola",
              "\(up(&wt, taller.any + 1300, taller.any, nil))")
        // 18-dic: la llamada termina en el 37,4 y alguien tose en el minuto 50. Igual se detiene sola.
        var w18 = SilenceWatch(askAfter: 600, stopAfter: 1200)
        let o18 = 37.4 * 60
        check(up(&w18, o18 + 610, o18 + 6, o18) == .asking(minutes: 10, others: true, stopIn: 596), "18-dic: avisa a los 10 min de terminar la llamada",
              "\(up(&w18, o18 + 610, o18 + 6, o18))")
        check(up(&w18, 50 * 60 + 10, 50 * 60 + 2, o18, rv: 1.5) != .stop, "18-dic: la tos del minuto 50 reinicia la cuenta")
        check(up(&w18, 50 * 60 + 2 + 1200, 50 * 60 + 2, o18) == .stop, "18-dic: y se detiene sola 20 min después (minuto 70), no a las 3 h")
        return fin()
    }
}
