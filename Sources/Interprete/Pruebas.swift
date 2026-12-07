import Foundation

/// Pruebas sin red de los filtros: los mismos casos que windows/tests/test_core.py (clases Repeticion y SalaDeEquipo,
/// y el nivelador de salida). `Interprete --probar-filtros` termina con código 1 si alguno falla.
enum FilterTests {
    final class Reloj {
        var t: TimeInterval
        init(_ t: TimeInterval) { self.t = t }
    }

    private static var fails = 0
    private static var count = 0

    private static func check(_ ok: Bool, _ what: String) {
        count += 1
        if !ok { fails += 1; print("FALLA: \(what)") }
    }

    /// (momento, tipo, valor): "o" texto escuchado, "t" texto traducido, "a" segundos de voz traducida.
    private static func runGuard(_ events: [(Double, String, Any)]) -> (EchoGuard, Double) {
        let r = Reloj(0)
        let g = EchoGuard(clock: { r.t })
        var played = 0
        for (t, kind, value) in events {
            r.t = t
            switch kind {
            case "o": g.source(value as! String)
            case "t": g.translated(value as! String)
            default:
                let out = g.audio([Float](repeating: 0, count: Int((value as! Double) * kTR)))
                played += out?.count ?? 0
            }
        }
        // `sameLanguage` se evalúa en el último momento, como en Python.
        return (g, Double(played) / kTR)
    }

    static func run() -> Int32 {
        // Repeticion -----------------------------------------------------------------------------------------------
        do {
            let (g, played) = runGuard([(1.5, "o", " ¿Qué pasa con"), (2.1, "t", "¿Qué"), (2.2, "o", " otro"), (2.4, "t", " pasa"),
                                        (2.5, "o", " tipo de"), (2.6, "a", 0.4), (2.9, "o", " negocios?"), (3.0, "t", " con"), (3.1, "a", 0.4),
                                        (3.2, "t", " otro"), (3.4, "t", " tipo"), (3.5, "a", 0.4), (3.8, "t", " de negocios"), (3.9, "a", 0.4)])
            check(g.state == .echo, "no repite: estado \(g.state)")
            check(played == 0, "no repite: sonaron \(played) s")
            check(g.sameLanguage, "no repite: el original debería oírse normal")
        }
        do {
            let (g, played) = runGuard([(2.8, "o", " Good morning"), (3.2, "t", "Buenos"), (3.7, "o", " everyone"), (3.75, "t", " días"),
                                        (3.8, "a", 0.4), (4.1, "t", " a"), (4.3, "a", 0.4), (4.5, "t", " todos"), (4.7, "a", 0.4)])
            check(g.state == .pass, "traducción real: estado \(g.state)")
            check(abs(played - 1.2) < 0.001, "traducción real: sonaron \(played) s en vez de 1,2")
            check(!g.sameLanguage, "traducción real: el original no debería subir")
        }
        do {
            let (_, played) = runGuard([(2.3, "o", " gracias por conectarse."), (9.8, "t", "Gracias"), (10.0, "a", 0.4),
                                        (10.1, "o", " Thanks for having me."), (10.4, "t", " por invitarme"), (10.6, "a", 0.4)])
            check(abs(played - 0.8) < 0.001, "frase anterior: sonaron \(played) s en vez de 0,8")
        }
        do {
            let (_, played) = runGuard([(1.0, "t", " Sí"), (1.1, "a", 0.3), (1.5, "a", 0.3), (1.9, "a", 0.3)])
            check(abs(played - 0.9) < 0.001, "sin texto a tiempo: sonaron \(played) s en vez de 0,9")
        }

        // SalaDeEquipo ---------------------------------------------------------------------------------------------
        let audio = [Float](repeating: 1, count: 2400)
        func sala() -> (Reloj, Compas, EchoGuard) {
            let r = Reloj(100)
            let c = Compas(clock: { r.t })
            return (r, c, EchoGuard(clock: { r.t }, compas: c))
        }
        do {
            let c = SalaCodigo.nuevo()
            check(c.count == 8 && c.allSatisfy { SalaCodigo.letras.contains($0) }, "código: \(c)")
            check(SalaCodigo.limpiar(" " + SalaCodigo.bonito(c).lowercased() + " ") == c, "código: limpiar el bonito")
            check(SalaCodigo.limpiar("abc") == "", "código: muy corto")
            check(SalaCodigo.limpiar(nil) == "", "código: vacío")
        }
        do {
            let (_, _, g) = sala()
            g.source("We should move the launch to next quarter. ")
            g.translated("Deberíamos mover el lanzamiento al próximo trimestre. ")
            check(g.audio(audio) != nil, "sin compañeros: debería traducirse")
            check(g.skippedTeam == 0, "sin compañeros: nada filtrado por la sala")
        }
        do {
            let (_, c, g) = sala()
            c.voz(2, true)
            g.source("We should move the launch to next quarter. ")
            g.translated("Deberíamos mover el lanzamiento. ")
            check(g.audio(audio) == nil, "compañero hablando: no debería traducirse")
            check(g.sameLanguage, "compañero hablando: el original debería oírse normal")
            check(g.skippedTeam > 0, "compañero hablando: debería contarse lo filtrado")
        }
        do {
            let (r, c, g) = sala()
            c.voz(2, true)
            r.t += 3
            c.voz(2, false)
            r.t += 0.5
            check(g.audio(audio) == nil, "cola: la llamada todavía trae la voz del compañero")
            r.t += 6
            g.source("Thanks, what about the budget for marketing? ")
            g.translated("Gracias, y el presupuesto de marketing? ")
            check(g.audio(audio) != nil, "cola: después habla alguien de verdad en inglés")
        }
        do {
            let (r, c, _) = sala()
            c.voz(2, true)
            r.t += 10
            check(!c.hablando(), "aviso perdido: debería caducar")
        }
        do {
            let (r, c, g) = sala()
            c.texto(["should", "move", "launch", "next", "quarter"])
            r.t += 4
            g.source("We should move the launch to next quarter. ")
            g.translated("Deberíamos mover el lanzamiento. ")
            check(g.audio(audio) == nil, "por el texto: no debería traducirse aunque el compañero ya calló")
        }
        do {
            let (r, c, g) = sala()
            c.texto(["should", "move", "launch", "next", "quarter"])
            r.t += 4
            g.source("Honestly the budget numbers look wrong again. ")
            g.translated("La verdad, los números del presupuesto. ")
            check(g.audio(audio) != nil, "texto distinto: sí debería traducirse")
        }
        do {
            let (r, c, _) = sala()
            let g = EchoGuard(clock: { r.t }, compas: c, sameLanguage: false)
            g.source("Hola a todos, partamos la reunión ahora. ")
            g.translated("Hola a todos, partamos la reunión ahora. ")
            r.t += 1
            check(g.audio(audio) != nil, "solo sala: con el filtro de idioma apagado, el español se repite como antes")
            c.voz(3, true)
            check(g.audio(audio) == nil, "solo sala: lo del compañero no")
        }

        // Voz original por la sala -----------------------------------------------------------------------------------
        do {
            final class R { var t = 100.0 }
            let r = R()
            let comp = Compuerta(clock: { r.t })
            let silencio = [Float](repeating: 0, count: 640), voz = [Float](repeating: 0.2, count: 640)
            var vacio = true
            for _ in 0..<5 { vacio = vacio && comp.pasar(silencio).isEmpty; r.t += 0.04 }
            check(vacio, "compuerta: el silencio no se manda")
            check(comp.pasar(voz).count == 1 + Compuerta.previo, "compuerta: la voz arranca con un poco de antes")
            r.t += 0.3
            check(comp.pasar(silencio).count == 1, "compuerta: sigue un rato después de la voz")
            r.t += 1
            check(comp.pasar(silencio).isEmpty, "compuerta: y después calla")

            let x = (0..<2400).map { Float(sin(2 * Double.pi * 300 * Double($0) / kTR)) }
            let y = a24k(a16k(x))
            check(a16k(x).count == 1600, "remuestreo: 2400 a 24 kHz son 1600 a 16 kHz")
            let err = (50..<(y.count - 50)).map { abs(y[$0] - x[$0]) }.max() ?? 1
            check(err < 0.05, "remuestreo: ida y vuelta casi igual (error \(err))")

            let c = Compas(clock: { r.t })
            check(!c.hablando(), "voz por la sala: sin nada, nadie habla")
            var d = Data()
            for _ in 0..<640 { var v = Int16(0.25 * 32767).littleEndian; withUnsafeBytes(of: &v) { d.append(contentsOf: $0) } }
            for _ in 0..<10 { c.vozOriginal(2, d) }
            check(c.oyendoVoz() && c.hablando(), "voz por la sala: la voz de un compañero cuenta como que habla")
            var out = [Float](repeating: 0, count: 2400)
            out.withUnsafeMutableBufferPointer { c.leerVoz($0.baseAddress!, 2400) }
            check((out.max() ?? 0) > 0.2, "voz por la sala: su voz suena (pico \(out.max() ?? 0))")
            let g = EchoGuard(clock: { r.t }, compas: c, sameLanguage: true)
            check(g.teamActive && g.audio(audio) == nil, "voz por la sala: mientras llega su voz, la llamada se calla y no se traduce")
            r.t += 2
            check(!c.oyendoVoz() && !c.hablando() && !g.teamActive, "voz por la sala: al rato de callar, vuelve todo a la normalidad")
        }

        // Nivelador de salida ----------------------------------------------------------------------------------------
        do {
            let agc = Agc(target: 0.5, maxGain: 6, release: 1)
            let n = Int(kTR * 4)
            let low = (0..<n).map { Float(0.05 * sin(2 * Double.pi * 220 * Double($0) / kTR)) }
            var out: [Float] = []
            for i in stride(from: 0, to: n, by: 2400) { out += agc.apply(Array(low[i..<min(n, i + 2400)])) }
            let lastPeak = out.suffix(Int(kTR)).map(abs).max() ?? 0
            check(lastPeak > 0.25, "nivelador: la voz baja debería subir (pico \(lastPeak))")
            check((out.map(abs).max() ?? 0) <= 1, "nivelador: no debería saturar")
            let loud = (0..<n).map { Float(0.9 * sin(2 * Double.pi * 220 * Double($0) / kTR)) }
            out = []
            for i in stride(from: 0, to: n, by: 2400) { out += agc.apply(Array(loud[i..<min(n, i + 2400)])) }
            check((out.suffix(Int(kTR)).map(abs).max() ?? 0) <= 1, "nivelador: la voz fuerte no debería saturar")
        }
        print(fails == 0 ? "Filtros: \(count) comprobaciones, todas bien" : "Filtros: \(fails) de \(count) comprobaciones fallaron")
        return fails == 0 ? 0 : 1
    }
}

/// Prueba de la sala de equipo contra el servidor real, sin audio.
/// `escuchar`: entra y mira si nota cuándo un compañero emite (y si el filtro dejaría de traducirlo).
/// `emitir`: espera a que haya otro, y emite unos segundos como si estuviera hablando con Intérprete.
enum RoomTest {
    static let frase = "We should move the launch to next quarter. "

    static func run(codigo: String, seconds: Double, mode: String, idle: Double) -> Int32 {
        let s = Sala(codigo: codigo)
        let start = Date()
        func t() -> String { String(format: "%5.1f s", Date().timeIntervalSince(start)) }
        func sleep(_ x: Double) { Thread.sleep(forTimeInterval: x) }
        var maxN = 0
        while Date().timeIntervalSince(start) < 15, s.compas.conectados < 2 { maxN = max(maxN, s.compas.conectados); sleep(0.1) }
        maxN = max(maxN, s.compas.conectados)
        print("\(t()) conectada=\(s.conectada), conectados=\(s.compas.conectados)")
        guard s.compas.conectados >= 2 else { print("RESULTADO: no llegó el otro participante"); s.close(); sleep(0.5); return 1 }
        if idle > 0 { print("\(t()) espero \(Int(idle)) s sin mandar nada (prueba de que la conexión sobrevive)"); sleep(idle) }
        var ok = true
        if mode == "emitir" {
            print("\(t()) emito: voz on, 3 s de voz original y «\(frase.trimmingCharacters(in: .whitespaces))»")
            s.dije(frase)
            let until = Date().addingTimeInterval(5)
            var k = 0
            while Date() < until {
                s.emitiendo(true)
                if k < 60 { s.miVoz((0..<1200).map { Float(0.3 * sin(2 * Double.pi * 220 * Double(k * 1200 + $0) / kTR)) }) }
                k += 1
                sleep(0.05)
            }
            s.emitiendo(false)
            print("\(t()) callé (voz off)")
            sleep(4)
        } else {
            let g = EchoGuard(compas: s.compas, sameLanguage: false)
            let audio = [Float](repeating: 0.1, count: 2400)
            var sawVoice = false, blockedWhileVoice = 0, ticks = 0, voiceTicks = 0
            var peak: Float = 0
            var words = Set<String>()
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if s.compas.hablando() {
                    if !sawVoice { print("\(t()) el compañero está emitiendo") }
                    sawVoice = true
                    ticks += 1
                    if g.audio(audio) == nil { blockedWhileVoice += 1 }
                } else if sawVoice {
                    break
                }
                words.formUnion(s.compas.palabras())
                if s.compas.oyendoVoz() { voiceTicks += 1 }
                var buf = [Float](repeating: 0, count: 2400)
                buf.withUnsafeMutableBufferPointer { s.compas.leerVoz($0.baseAddress!, 2400) }
                peak = max(peak, buf.map(abs).max() ?? 0)
                sleep(0.1)
            }
            print("\(t()) palabras recibidas: \(words.sorted())")
            print("\(t()) mientras emitía: \(blockedWhileVoice) de \(ticks) trozos de voz no se tradujeron de vuelta (filtro de sala)")
            print("\(t()) voz original del compañero: llegó en \(voiceTicks) de \(ticks) lecturas, pico \(String(format: "%.2f", peak))")
            // Ya calló: lo que siga llegando por la llamada con esas palabras tampoco se traduce (camino por el texto).
            sleep(1.5)
            let gText = EchoGuard(compas: s.compas, sameLanguage: false)
            gText.source(frase)
            let byText = gText.audio(audio) == nil
            let gOther = EchoGuard(compas: s.compas, sameLanguage: false)
            gOther.source("Honestly the budget numbers look wrong again. ")
            let otherPasses = gOther.audio(audio) != nil
            print("\(t()) ya callado, misma frase por la llamada: \(byText ? "no se traduce" : "SE TRADUCE") ; otra frase: \(otherPasses ? "sí se traduce" : "NO SE TRADUCE")")
            ok = sawVoice && blockedWhileVoice == ticks && ticks > 0 && byText && otherPasses && voiceTicks > 10 && peak > 0.2
                && words.isSuperset(of: ["should", "move", "launch", "next", "quarter"])
        }
        s.close()
        sleep(0.5)
        print("RESULTADO: \(ok ? "bien" : "MAL")")
        return ok ? 0 : 1
    }
}
