import Foundation

/// Texto a palabras comparables: minúsculas, sin tildes ni signos. Cada carácter chino, japonés o coreano va solo.
/// Tiene que dar exactamente lo mismo que `_norm` de la versión Windows (core.py): las palabras viajan entre las apps
/// de una sala de equipo y se comparan tal cual.
func normWords(_ text: String) -> [String] {
    var out: [String] = []
    var cur = String.UnicodeScalarView()
    for ch in text.lowercased().decomposedStringWithCanonicalMapping.unicodeScalars {
        if isCombining(ch) { continue }
        if isAlnum(ch) {
            if ch.value >= 0x2E80 {
                if !cur.isEmpty { out.append(String(cur)); cur = String.UnicodeScalarView() }
                out.append(String(ch))
            } else {
                cur.append(ch)
            }
        } else if !cur.isEmpty {
            out.append(String(cur)); cur = String.UnicodeScalarView()
        }
    }
    if !cur.isEmpty { out.append(String(cur)) }
    return out
}

/// Igual que `str.isalnum()` de Python para un carácter: letra (categorías L*) o número (con tipo numérico).
func isAlnum(_ s: Unicode.Scalar) -> Bool {
    switch s.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
    default: return s.properties.numericType != nil
    }
}

/// Igual que `unicodedata.combining()` de Python: marca que se combina con la letra anterior (tildes sueltas).
func isCombining(_ s: Unicode.Scalar) -> Bool { s.properties.canonicalCombiningClass.rawValue != 0 }

/// Palabra con contenido: 4 letras o más, o un carácter chino, japonés o coreano.
func isStrongWord(_ w: String) -> Bool {
    guard let f = w.unicodeScalars.first else { return false }
    return w.unicodeScalars.count >= 4 || f.value >= 0x2E80
}

private func startsWith(_ a: String, _ b: String) -> Bool { a.unicodeScalars.starts(with: b.unicodeScalars) }

/// Evita que el intérprete repita lo que ya viene en el idioma de quien escucha, y (con sala de equipo) que traduzca
/// de vuelta lo que emite un compañero. Port directo de `EchoGuard` de la versión Windows (core.py), con los mismos
/// umbrales.
///
/// El modelo de traducción, cuando alguien habla en el idioma de destino, lo repite con otras palabras. Aquí se compara
/// el texto de lo que el modelo va a decir con el texto de lo que se escuchó (los dos llegan antes que la voz): si son
/// casi las mismas palabras, es una repetición y esa voz no se reproduce. No depende del idioma.
///
/// `source`, `translated` y `audio` se llaman desde la cola de la conexión con OpenAI; `sameLanguage` desde otra.
final class EchoGuard {
    enum State: String { case hold = "espera", pass = "pasa", echo = "repite" }

    private let clock: () -> TimeInterval
    private let lock = NSLock()
    /// Sala de equipo: lo que emiten los compañeros no se traduce de vuelta.
    let compas: Compas?
    /// Falso: solo se filtra lo de los compañeros (el filtro de «ya viene en tu idioma» está apagado).
    private let same: Bool
    private var src: [(TimeInterval, String)] = []    // (momento, palabra) de lo escuchado
    private var srcTail = ""                           // palabra de lo escuchado que aún puede seguir creciendo
    private var out: [String] = []                     // palabras de lo que dice el modelo en esta intervención
    private var outTail = ""
    private var lastOut: TimeInterval = -1e9
    private var lastSrc: TimeInterval = -1e9
    private var srcRun: TimeInterval = -1e9            // cuándo empezó la racha actual de habla escuchada
    private var teamUntil: TimeInterval = -1e9
    private(set) var state = State.pass
    private var pending: [[Float]] = []
    private var holdSince: TimeInterval?
    /// Muestras descartadas en la última llamada a `audio` (0 si se guardaron para decidir después o si pasaron).
    /// Quien reproduce las cambia por silencio: así la cola de reproducción no se queda sin audio en plena voz.
    private var dropped = 0
    var lastDropped: Int { lock.lock(); defer { lock.unlock() }; return dropped }
    /// Segundos de voz repetida que no se reprodujeron.
    private(set) var skipped = 0.0
    /// Segundos de traducción de un compañero de la sala que no se tradujeron de vuelta.
    private(set) var skippedTeam = 0.0

    init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, compas: Compas? = nil, sameLanguage: Bool = true) {
        self.clock = clock
        self.compas = compas
        same = sameLanguage
    }

    // MARK: Texto

    /// Une los trozos de texto en palabras. Devuelve (palabras completas, resto que puede seguir creciendo).
    static func words(_ tail: String, _ delta: String) -> ([String], String) {
        let text = Array((tail + delta).unicodeScalars)
        guard let last = text.last, isAlnum(last) else { return (normWords(tail + delta), "") }
        var cut = text.count
        while cut > 0 && (isAlnum(text[cut - 1]) || isCombining(text[cut - 1])) { cut -= 1 }
        var a = String.UnicodeScalarView(), b = String.UnicodeScalarView()
        a.append(contentsOf: text[0..<cut]); b.append(contentsOf: text[cut...])
        return (normWords(String(a)), String(b))
    }

    /// Texto de lo que se escuchó (la transcripción del original), a trozos.
    func source(_ delta: String) {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if now - lastSrc > 1.5 { srcRun = now }
        lastSrc = now
        let (done, rest) = EchoGuard.words(srcTail, delta)
        srcTail = rest
        src += done.map { (now, $0) }
        src = Array(src.filter { now - $0.0 < 15 }.suffix(80))
    }

    /// Texto de lo que el modelo va a decir, a trozos.
    func translated(_ delta: String) {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if now - lastOut > 1.5 {                         // intervención nueva: se decide de nuevo
            out = []; outTail = ""
            state = .hold
            holdSince = nil
        }
        lastOut = now
        let (done, rest) = EchoGuard.words(outTail, delta)
        outTail = rest
        out = Array((out + done).suffix(12))
        decide()
    }

    /// Compara las palabras con contenido de lo que dice el modelo con lo recién escuchado.
    private func decide() {
        let now = clock()
        let heard = Set(src.filter { now - $0.0 < 6.0 }.map(\.1))
        let partial = normWords(srcTail).last ?? ""
        let words = Array(out.filter(isStrongWord).suffix(4))
        var hits = words.filter { heard.contains($0) || (!partial.isEmpty && startsWith(partial, $0)) }.count
        var n = words.count
        let cur = normWords(outTail).filter(isStrongWord)
        if let c = cur.last {                            // la palabra que el modelo está diciendo cuenta si ya se reconoce
            n += 1
            hits += heard.contains(where: { startsWith($0, c) }) || startsWith(partial, c) ? 1 : 0
        }
        if n == 0 { return }
        let frac = Double(hits) / Double(n)
        if !same { state = .pass; return }
        switch state {
        case .hold:
            if hits == 0 { state = .pass }               // la primera palabra ya es distinta: es traducción, sin esperar
            else if n >= 2 { state = frac >= 0.6 ? .echo : .pass }
        case .pass:
            if n >= 3 && frac >= 0.75 { state = .echo }
        case .echo:
            if n >= 3 && frac <= 0.34 { state = .pass }
        }
    }

    // MARK: Audio

    /// Lo que se está escuchando es la traducción que emite un compañero de la sala.
    private func fromTeam() -> Bool {
        guard let c = compas else { return false }
        let now = clock()
        if c.hablando() {
            teamUntil = now + 0.8
            return true
        }
        // Por el texto: lo recién escuchado coincide con lo que un compañero avisó que estaba emitiendo. Cubre la demora
        // de la llamada y del modelo, que siguen entregando esa voz después de que el compañero calló.
        let heard = Array(src.filter { now - $0.0 < 6.0 && isStrongWord($0.1) }.map(\.1).suffix(8))
        if heard.count >= 2 {
            let said = c.palabras()
            if !said.isEmpty, Double(heard.filter { said.contains($0) }.count) / Double(heard.count) >= 0.5 {
                teamUntil = now + 0.8
                return true
            }
        }
        return now < teamUntil
    }

    /// Voz traducida recién llegada. Devuelve lo que hay que reproducir (puede ser nada).
    func audio(_ samples: [Float]) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        let held = pending.reduce(0) { $0 + $1.count }
        dropped = 0
        if fromTeam() {
            skippedTeam += Double(held + samples.count) / kTR
            dropped = held + samples.count
            pending = []
            return nil
        }
        if state == .hold {
            if holdSince == nil { holdSince = now }
            if now - holdSince! < 0.7 {
                pending.append(samples)
                return nil
            }
            state = .pass                                // sin texto a tiempo: ante la duda, se traduce
        }
        if state == .echo {
            skipped += Double(held + samples.count) / kTR
            dropped = held + samples.count
            pending = []
            return nil
        }
        if !pending.isEmpty {
            let all = pending.flatMap { $0 } + samples
            pending = []
            return all
        }
        return samples
    }

    /// Habla un compañero de la sala (su voz original o su traducción). Con la voz original por la sala, mientras sea
    /// cierto la llamada se silencia: lo que trae es su traducción, y su voz ya suena por la sala.
    var teamActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return compas != nil && fromTeam()
    }

    /// Cierto mientras quien habla ya lo hace en el idioma de quien escucha (o es un compañero de la sala):
    /// el original debe oírse a volumen normal.
    var sameLanguage: Bool {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if compas != nil && fromTeam() { return true }
        if !same { return false }
        if state == .echo && now - lastOut < 2.5 { return true }
        // El modelo a veces ni siquiera repite: se oye hablar hace rato y no dice nada.
        return now - lastSrc < 1.5 && now - srcRun > 2.5 && now - lastOut > 3.0
    }
}

extension Config {
    /// Si alguien ya habla en tu idioma, no se traduce ni se repite (y se le oye a volumen normal). Activo por defecto.
    static var noRepeatMyLanguage: Bool { settings["no_repetir_mi_idioma"] as? Bool ?? true }
}
