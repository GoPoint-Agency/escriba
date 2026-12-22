import Foundation

/// Las pausas de una grabación, sobre el reloj de la reunión (segundos desde que empezó, según el reloj del equipo).
/// Lo que se captura durante una pausa se descarta y lo de después se corre hacia atrás: el audio y la
/// transcripción quedan sin el hueco, como en una grabadora. Se usa desde varios hilos.
final class PauseClock {
    private let lock = NSLock()
    private var closed: [(start: Double, end: Double)] = []
    private var openStart: Double?

    var isPaused: Bool { locked { openStart != nil } }

    func pause(at t: Double) { locked { if openStart == nil { openStart = t } } }

    func resume(at t: Double) {
        locked {
            guard let s = openStart else { return }
            closed.append((s, max(s, t)))
            openStart = nil
        }
    }

    /// El tiempo grabado que corresponde a `t`, o nil si `t` cae dentro de una pausa.
    /// `pauses` dice cuántas pausas terminaron antes de `t`: si cambia, lo que llega viene después de una pausa.
    func map(_ t: Double) -> (time: Double, pauses: Int)? {
        locked {
            if let s = openStart, t >= s { return nil }
            var off = 0.0, n = 0
            for p in closed {
                if t >= p.end { off += p.end - p.start; n += 1 }
                else if t >= p.start { return nil }
                else { break }
            }
            return (t - off, n)
        }
    }

    /// Segundos en pausa hasta `t`, contando la pausa en curso.
    func pausedTotal(at t: Double) -> Double {
        locked {
            var total = 0.0
            for p in closed where p.start < t { total += min(p.end, t) - p.start }
            if let s = openStart, t > s { total += t - s }
            return total
        }
    }

    /// Cuánto lleva la pausa en curso en `t`; nil si no está en pausa.
    func openFor(at t: Double) -> Double? { locked { openStart.map { max(0, t - $0) } } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// Hasta dónde se oyó hablar, en segundos grabados, para notar que la reunión terminó y la grabación sigue.
/// Se usa desde varios hilos. Lo que no cuenta como voz de la reunión:
/// - frases con menos de un segundo de voz (avisos de Slack, golpes, teclas);
/// - un sonido parejo de casi un minuto sin una sola pausa (música, un ventilador, un video): la voz de una conversación siempre respira;
/// - tus propios dictados con ⌥, que el micrófono de la grabación también escucha.
final class VoiceLog {
    static let minimumVoiced = 1.0
    static let dictationMargin = 1.0

    private let lock = NSLock()
    private var any = 0.0
    private var others: Double?
    private var history: [(end: Double, voiced: Double)] = []
    private var open: [String: Double] = [:]
    private var dictations: [(start: Double, end: Double)] = []
    private var dictationOpen: Double?

    func heard(_ s: Segment) {
        lock.lock()
        defer { lock.unlock() }
        open[s.track] = nil   // la frase que estaba abierta en esta pista ya se cerró
        guard VoiceLog.isConversation(s) else { return }
        if s.track == "mic", overlapsDictation(s) { return }
        any = max(any, s.end)
        if s.track == "sys" { others = max(others ?? 0, s.end) }
        history.append((s.end, s.voiced))
        history.removeAll { $0.end < s.end - 600 }
    }

    /// Una frase cuenta si tiene al menos un segundo de voz y no es un sonido parejo de casi un minuto
    /// (una frase se corta sola a los 55 s solo si nunca hubo una pausa de un cuarto de segundo).
    static func isConversation(_ s: Segment) -> Bool {
        guard s.voiced >= minimumVoiced else { return false }
        let len = s.end - s.start
        return !(len >= 50 && s.voiced >= len * 0.85)
    }

    /// Una frase con al menos un segundo de voz que todavía no se cierra (la pista avisa desde session.queue).
    func setOpen(_ track: String, since start: Double) {
        lock.lock()
        open[track] = start
        lock.unlock()
    }

    /// Segundos de voz de la reunión en los últimos `window` segundos.
    func voiced(within window: Double, at now: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return history.filter { $0.end >= now - window }.reduce(0) { $0 + $1.voiced }
    }

    func dictationBegan(at t: Double) {
        lock.lock()
        dictationOpen = t
        lock.unlock()
    }

    func dictationEnded(at t: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard let s = dictationOpen else { return }
        dictations.append((s, max(s, t)))
        dictationOpen = nil
    }

    private func overlapsDictation(_ s: Segment) -> Bool {
        let m = VoiceLog.dictationMargin
        if let o = dictationOpen, s.end >= o - m { return true }
        return dictations.contains { s.start <= $0.end + m && s.end >= $0.start - m }
    }

    /// `any`: la última voz de la reunión en cualquier pista. `others`: la última voz que llegó por el audio del Mac
    /// (los demás de una llamada, o un video), nil si no hubo. `openSince`: desde cuándo hay una frase con voz que
    /// todavía no se cierra, si la hay.
    var snapshot: (any: Double, others: Double?, openSince: Double?) {
        lock.lock()
        defer { lock.unlock() }
        return (any, others, open.values.min())
    }
}

/// Si la grabación es de una llamada y si esa llamada ya terminó, según las apps que tienen el micrófono abierto
/// (Meet en el navegador, Zoom, Teams, WhatsApp, FaceTime, Discord…). Es una señal firme: un video que suena en una
/// reunión presencial no abre el micrófono, y al salir de una llamada la app lo suelta.
/// - Es llamada cuando una app lleva 30 s seguidos con el micrófono durante la grabación (queda marcada).
/// - La llamada terminó cuando suelta el micrófono una de las apps que lo tenían la última vez que hablaron los demás;
///   si lo vuelve a tomar, sigue. Así no cuentan una app que se usó un rato al principio, Discord si saliste del canal
///   antes, ni una app que no tenía nada que ver con los demás. Una app que nunca lo suelta (Discord quieto en un
///   canal) marca llamada, pero nunca dice que terminó: entonces solo se avisa.
/// Lógica pura: la app le pasa lo que dice macOS (desde macOS 14.2; antes nunca se marca y solo se avisa).
struct CallSignal {
    /// Segundos seguidos que otra app tiene que tener el micrófono para contar (deja fuera un dictado corto de otra app).
    static let sustain = 30.0
    private var streaks: [String: Double] = [:]
    private var holding: Set<String> = []
    private var atOthers: Set<String> = []
    private(set) var apps: Set<String> = []
    /// Cuándo soltó el micrófono una app de la llamada (la llamada terminó); nil mientras la llamada siga abierta.
    private(set) var endedAt: Double?
    var confirmed: Bool { !apps.isEmpty }

    /// `users`: cada proceso con el micrófono abierto y cuántos dispositivos de entrada usa.
    mutating func observe(_ users: [(app: String, devices: Int)], at t: Double) {
        let now = Set(users.filter { CallSignal.counts($0.app, devices: $0.devices) }.map(\.app))
        for a in now where streaks[a] == nil { streaks[a] = t }
        for a in Array(streaks.keys) where !now.contains(a) { streaks[a] = nil }
        for (a, since) in streaks where t - since >= CallSignal.sustain { apps.insert(a) }
        holding = now
        updateEnded(t)
    }

    /// Hablaron los demás: las apps de llamada que tienen el micrófono ahora son las de esta llamada.
    mutating func othersSpoke(at t: Double) {
        atOthers = holding.intersection(apps)
        updateEnded(t)
    }

    private mutating func updateEnded(_ t: Double) {
        if atOthers.isEmpty || atOthers.isSubset(of: holding) { endedAt = nil } else if endedAt == nil { endedAt = t }
    }

    /// Lo que no cuenta como llamada: Escriba e Intérprete, procesos sin dispositivo de entrada (la captura de pantalla
    /// que usa la misma grabación), procesos sin nombre (grabadoras de terminal) y los servicios de macOS (Siri, dictado,
    /// Ajustes). FaceTime (y su servicio de conferencias) y Safari sí cuentan.
    static func counts(_ app: String, devices: Int) -> Bool {
        guard devices > 0, !app.isEmpty, app != "?", !app.hasPrefix("com.gopoint.") else { return false }
        if app.hasPrefix("com.apple.") {
            return ["com.apple.FaceTime", "com.apple.avconferenced", "com.apple.WebKit", "com.apple.Safari"].contains { app.hasPrefix($0) }
        }
        return true
    }
}

/// Cuándo avisar que la reunión parece haber terminado y cuándo detener sola la grabación.
/// Lógica pura, en segundos grabados (las pausas no cuentan), para probarla sin audio.
///
/// - Llamada (`lastOthers` no es nil: otra app tuvo el micrófono y los demás hablaron): se avisa cuando los demás
///   llevan `askAfter` sin oírse y tú también llevas dos minutos callado (no se interrumpe a quien presenta), o cuando
///   los demás llevan 2,5 veces ese plazo aunque tú sigas hablando. El aviso se queda puesto hasta que los demás
///   vuelvan a hablar o respondas. Al aparecer se decide si puede detenerse sola: solo si nadie siguió hablando más
///   de 10 minutos después de que callaran los demás. Mientras está puesto, una voz suelta solo reinicia la cuenta;
///   una conversación sostenida (medio minuto de voz en dos minutos) la desarma. Se detiene sola si la app de la
///   llamada ya soltó el micrófono (hace dos minutos o más), nadie responde y no habla nadie en ninguna pista por
///   `stopAfter`. Si la llamada sigue abierta, solo se avisa.
/// - Reunión presencial: se avisa tras `askAfter` sin voz y nunca se detiene sola. El aviso se va cuando vuelven
///   a hablar de verdad (unos segundos de voz), no con un ruido suelto.
struct SilenceWatch {
    enum State: Equatable {
        case normal
        /// `minutes`: hace cuánto no se oye a los demás (o a nadie). `stopIn`: segundos que faltan para detenerse sola.
        case asking(minutes: Int, others: Bool, stopIn: Int?)
        case stop
    }

    /// En una llamada, cuánto tienes que llevar callado tú para que se pregunte (antes del segundo plazo).
    static let ownQuiet = 120.0
    /// En una llamada, a cuántas veces el plazo del aviso se pregunta aunque tú sigas hablando.
    static let busyMicFactor = 2.5
    /// Presencial: segundos de voz en los últimos dos minutos para dar por hecho que volvieron a hablar.
    static let resumeVoice = 5.0
    /// Solo puede detenerse sola si, al aparecer el aviso, la última voz quedó a menos de esto de la de los demás.
    static let callEndNear = 600.0
    /// Segundos de voz en los últimos dos minutos que cuentan como conversación sostenida (desarman la detención).
    static let sustainedTalk = 30.0
    /// Desde que la app de la llamada soltó el micrófono, cuánto se espera como mínimo antes de detenerse sola.
    static let afterCallEnd = 120.0

    var askAfter: Double
    var stopAfter: Double
    private var keptAt = 0.0
    private var asking = false
    private var armed = false
    private var othersAtAsk: Double?
    private var voiceAtAsk = 0.0

    init(askAfter: Double, stopAfter: Double) {
        self.askAfter = askAfter
        self.stopAfter = stopAfter
    }

    /// `recentVoice`: segundos de voz de la reunión en los últimos dos minutos.
    /// `callEnded`: cuándo la app de la llamada soltó el micrófono (nil si la llamada sigue abierta o no se sabe).
    mutating func update(recorded r: Double, lastVoice v: Double, lastOthers o: Double?, recentVoice: Double, callEnded: Double?) -> State {
        guard askAfter > 0 else { asking = false; return .normal }
        let quietAll = r - max(v, keptAt)
        if let o {
            // Los demás volvieron a hablar (o el aviso venía de antes de que hubiera llamada): se decide de nuevo.
            if asking, o > (othersAtAsk ?? -.infinity) { asking = false }
            let quietOthers = r - max(o, keptAt)
            if !asking {
                let youQuiet = quietAll >= min(SilenceWatch.ownQuiet, askAfter)
                guard quietOthers >= askAfter, youQuiet || quietOthers >= askAfter * SilenceWatch.busyMicFactor else { return .normal }
                asking = true
                othersAtAsk = o
                // Solo se detiene sola si su plazo es más largo que el del aviso (el aviso siempre alcanza a verse antes)
                // y si nadie siguió hablando mucho rato después de los demás.
                armed = stopAfter > askAfter && v - max(o, keptAt) <= SilenceWatch.callEndNear
            }
            if armed, recentVoice >= SilenceWatch.sustainedTalk { armed = false }   // alguien está conversando
            let minutes = Int((r - o) / 60)
            guard armed, stopAfter > askAfter, let ended = callEnded else { return .asking(minutes: minutes, others: true, stopIn: nil) }
            let left = max(stopAfter - quietAll, SilenceWatch.afterCallEnd - (r - ended))
            if left <= 0 { return .stop }
            return .asking(minutes: minutes, others: true, stopIn: Int(left.rounded(.up)))
        }
        if asking, v > voiceAtAsk, recentVoice >= SilenceWatch.resumeVoice { asking = false }   // volvieron a hablar
        if !asking {
            guard quietAll >= askAfter else { return .normal }
            asking = true
            armed = false
            othersAtAsk = nil
            voiceAtAsk = v
        }
        return .asking(minutes: Int((r - voiceAtAsk) / 60), others: false, stopIn: nil)
    }

    /// Mostró que sigue ahí («Seguir», pausar o reanudar, prender «Detener sola»): el silencio se vuelve a contar desde
    /// aquí y el próximo aviso decide de nuevo si puede detenerse sola.
    mutating func keep(at recorded: Double) {
        keptAt = recorded
        asking = false
        armed = false
        othersAtAsk = nil
    }
}

/// Qué queda de la reunión al quitarle el silencio del final. Lógica pura, para probarla sin grabar.
enum Recorte {
    /// Hasta dónde guardar si el final es puro silencio: un minuto después de la última voz.
    /// nil si no hay suficiente silencio que quitar (menos de medio minuto).
    static func punto(lastVoice: Double, recorded: Double) -> Double? {
        let cut = lastVoice + 60
        return cut < recorded - 30 ? cut : nil
    }

    /// Las frases que empiezan antes del corte se quedan enteras, y el audio llega al menos hasta donde termina
    /// la última de ellas: nunca se corta una frase que sí entró al documento.
    static func aplicar(_ utts: [Utterance], cut: Double?) -> (kept: [Utterance], audioLimit: Double?) {
        guard let cut else { return (utts, nil) }
        let kept = utts.filter { $0.start < cut }
        return (kept, max(cut, kept.map(\.end).max() ?? 0))
    }

    /// 75 → "1 h 15 min"; 12 → "12 min".
    static func minutos(_ m: Int) -> String {
        guard m >= 60 else { return "\(m) min" }
        return m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min"
    }
}
