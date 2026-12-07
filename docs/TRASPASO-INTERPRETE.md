# Traspaso de Intérprete (12-nov-2026)

Desde el 12-nov Intérprete se sigue en el chat APP INTERPRETE; APP ESCRIBA queda solo para Escriba.

## Qué es
App separada de Escriba el 12-nov. Escriba = lo que escribe (reuniones, dictado, dictado traducido). Intérprete = lo que habla (escuchar en español, que te escuchen en inglés, modo intérprete).

## Dónde vive
- Código: ~/Developer/escriba (mismo repo para las dos), público en https://github.com/GoPoint-Agency/escriba, main, MIT.
  - Sources/Comun: compartido (Config, Audio, AudioDevices, Base). Si lo cambias, avisa a APP ESCRIBA.
  - Sources/Interprete: App.swift, Ajustes.swift, Translator.swift, Feeder.swift, Playout.swift, SystemTap.swift, VoiceOut.swift, VirtualMicInstaller.swift, main.swift, Identidad.swift.
  - Sources/Escriba: no tocar.
- Compilar: `./build.sh interprete [--no-install]`. Bundle com.gopoint.interprete, ~/Applications/Interprete.app, Info-Interprete.plist, AppIcon-Interprete.icns (tools/icono.swift con argumento `interprete`).
- Ajustes y registro: ~/Library/Application Support/Interprete/config.json e interprete.log.
- Clave de OpenAI: la suya o, si no tiene, la de Escriba (Config.sibling). La primera vez copia los ajustes de traducción de Escriba (Config.adoptFromEscriba).
- Firma: identidad local (.firma.local, fuera del repo). Sin Developer ID ni notarización (Toma ya la tiene; ver chat APP TOMA).

## Publicado (web-gopoint, commit 5a69aa2)
- Landing /interprete: client/src/pages/Interprete.tsx e Interprete.css. Reusa clases ep- de Escriba.css y suma in-. Cambios de clases ep- van en Interprete.css. Logo GitHub: client/src/components/LogoGitHub.tsx.
- Instalador: `curl -fsSL https://gopointagency.com/interprete/instalar.sh | bash` (client/public/interprete/). En menú Productos, /productos, sitemap, robots, route-meta.js, server.js (REACT_PAGES_WITH_STATIC_DIR).
- Versión nueva: `./build.sh --no-install`, `./publicar.sh <versión>`, copiar SOLO dist/web-<versión>/interprete/ a client/public/interprete/ borrando el zip anterior.

## Convivencia con Escriba (probado)
- Ventana ancla invisible al abrir: sin ella Escriba no puede excluir su audio de las grabaciones.
- Cuando Intérprete pone el micrófono virtual como del sistema, Escriba lee el micrófono real aparte.
- Micrófono puente «Micrófono Intérprete» (UID com.gopoint.interprete.microfono); el viejo «Micrófono Escriba» se reconoce y se limpia.
- El dictado de Escriba avisa que no funciona mientras Intérprete traduce la voz.

## Traducción (medido 10-nov)
- gpt-realtime-translate, wss://api.openai.com/v1/realtime/translations, PCM16 24 kHz en trozos de 200 ms, US$0,034/min por sentido.
- Empieza entre 1 s antes y 1,4 s después del fin de la frase; termina ~3 s después. No hay parámetro de velocidad.
- Descartado: adelantar silencio al modelo (ganaba 0,3-0,8 s, +16-29 % costo, 3 de 26 pruebas mal).
- Volumen del original 10 % / 4 % mientras suena (macOS 14.2).
- Log por sesión: «retraso: en N frases… Cola… Red…».
- Telegram sí; WhatsApp no (rechaza micrófonos virtuales). Meet/Zoom/Teams sin probar.
- Alternativa vista por Seba: Gemini 3.5 Live Translate (vista previa, ~US$0,037/min, sesiones de 15 min). Sin probar.

## Pruebas (Interprete --…)
--traducir, --simular, --reproducir, --acelerar, --escuchar, --grabar-app, --apps-microfono (mirar antes de probar con sonido), --que-microfono, --probar-microfono-virtual; con la app --autotest-traducir|voz|interprete (ESCRIBA_PRUEBA_S, ESCRIBA_DIR, ESCRIBA_VOZ_ARCHIVO). Audios en build/lat/. Las pruebas suenan por los audífonos de Seba.

## Pendiente
1. Probar en una llamada real desde la separación.
2. Jesús debe instalar Intérprete aparte (BlackHole ya lo tiene).
3. Developer ID y notarización.
4. Probar en Meet, Zoom y Teams.

## 23-nov-2026: voz fija, voz original de fondo y retraso (pedido de Seba por los comentarios de Jesús)
- **Voz con que me escuchan** (menú, `voz_traduccion`: auto | hombre | mujer). `gpt-realtime-translate` NO deja elegir voz (`Unknown parameter: 'session.audio.output.voice'`, probado); imita la que escucha y a veces sale de otro género. Con hombre o mujer se usa otro motor: `gpt-realtime-2.1` por `wss://api.openai.com/v1/realtime` como intérprete (voces `cedar` y `marin`, velocidad 1,15, `server_vad` con 250 ms de silencio y `create_response: false`).
- Con voz fija cada frase se traduce sola: al llegar `input_audio_buffer.committed` se pide `response.create` con `conversation: "none"` e `input: [item_reference]`, una a la vez y en orden, y se borra el ítem al terminar. Con la conversación normal y respuesta automática se vio: frases perdidas («Conversation already has an active response»), una repetida y una inventada. No volver a ese esquema.
- No se manda audio hasta recibir `session.updated`: si OpenAI rechaza los ajustes, el modelo queda sin instrucciones y contesta como asistente (se vio en una prueba).
- Retraso medido (es5p.wav, 5 frases): automática empieza -0,2 s respecto del fin de la frase y termina +2,7 s; voz fija empieza +1,5 a +1,7 s y termina +3,6 a +4,0 s. Bajar el silencio a 200 ms, el colchón a 80 ms o usar `semantic_vad` no mejoró (semantic empeoró). El piso es el modelo.
- **Mi voz original de fondo** (menú, `mi_voz_original`, por defecto 0,10): la voz del micrófono real se mezcla en el micrófono virtual por debajo de la traducción y baja a la mitad mientras suena (`ownVoice` en VoiceOut.swift). Probado grabando BlackHole.
- Pruebas: `ESCRIBA_VOZ_FIJA=cedar|marin Interprete --traducir|--simular ...`; variables `ESCRIBA_VOZ_SILENCIO_MS`, `ESCRIBA_VOZ_VELOCIDAD`, `ESCRIBA_VOZ_SEMANTICA`, `ESCRIBA_COLCHON_MS`, `ESCRIBA_SALIDA_EXTRA` (JSON extra para audio.output del modelo de traducción).
- Sin medir: costo real del motor de voz fija (precio de lista de audio: US$32 entrada y US$64 salida por millón de tokens). Sin probar: llamada real con voz fija, y si `cedar` y `marin` suenan bien en español (solo se probó hacia inglés).

## 2-dic-2026: no repetir lo que ya viene en tu idioma y sala de equipo (traído desde Windows)
- Rama `mac-sala-y-no-repetir`. Port de los commits de Windows b7c8503 (volumen), 472f859 (no repetir) y dbc8560 (sala de equipo); mismos umbrales y mismo protocolo, para que Mac y Windows estén en la misma sala.
- **Nivelador** (`Nivel.swift`, `Agc`): la voz traducida se nivela en los dos sentidos (0,5, máx. x6) y lo que va al modelo desde el micrófono (0,12, máx. x12). La voz original de fondo va tal cual. Bajar el original en los dos modos de captura ya estaba en Mac con la captura por proceso (14.2); con la captura de pantalla de sistemas más viejos no se puede.
- **No repetir lo que ya viene en español** (menú, `no_repetir_mi_idioma`, activo por defecto; `EchoGuard.swift`): la traducción de lo que escuchas pide también la transcripción del original (`gpt-realtime-whisper`) y compara palabras: si el modelo va a decir casi lo mismo que se escuchó, esa voz no suena y el original pasa a volumen normal (`AudioRing.setPassthrough`, desde el `pump` cada 50 ms). La voz que no se reproduce se cambia por silencio del mismo largo (si no, `Playout` lo toma como corte de red, agranda el colchón y atrasa lo que sigue; Windows no tiene colchón adaptable). `normWords` da exactamente lo mismo que `_norm` de Windows (cotejado con 20 frases con tildes, ñ, chino, coreano, japonés, números y emojis).
- **Sala de equipo** (menú; `Sala.swift`; `sala_codigo`): código de 8 letras (`ABCD-2345`, sin 0/O/1/I), servidor `wss://sala.31-97-248-157.sslip.io/s/<código>` (`INTERPRETE_SALA_URL` lo cambia), mensajes `{"t":"voz","on":…}` y `{"t":"txt","w":[…]}`; el servidor agrega `de` y avisa `{"t":"sala","n":…}`. La traducción de tu voz avisa cada 50 ms si está emitiendo (renueva cada 1,5 s) y manda sus palabras; la traducción de lo que escuchas no reproduce lo que emite un compañero (mientras habla, 1,2 s después, o si lo escuchado coincide con sus palabras) y deja el original a volumen normal. Hasta el 7-dic solo viajaban esos avisos; desde la voz original entre compañeros (abajo) también viaja la voz del micrófono. Al abrir la app vuelve a la sala guardada. Cambiar de sala con la traducción de lo que escuchas activa pide detenerla y activarla de nuevo (igual que Windows).
- Niveles nuevos «Alta» (0,40) y «Muy alta» (0,70) en «Mi voz original de fondo» y en «Volumen de la voz original» (con voz encima: 0,16 y 0,28). El tope de la voz original de fondo subió de 0,5 a 1.
- Pruebas: `Interprete --probar-filtros` (los casos de `windows/tests/test_core.py`, sin red), `--normalizar` (lee líneas, devuelve las palabras en JSON), `--sala-probar <código> <segundos> <escuchar|emitir> [espera_s]` contra el servidor real, y `ESCRIBA_FILTRO=1` con `--traducir`/`--simular` para medir el filtro con OpenAI. Usar `ESCRIBA_DIR` de prueba para no tocar el config.json real.

## 7-dic-2026: voz original entre compañeros por la sala (Jesús en Thanos msg 4529, Seba «Hazlo» msg 4531)
- Pedido: en una reunión con un cliente en inglés, Jesús (Mac) y Manuel (Windows) quieren oírse entre ellos con su propia voz en español; el cliente los oye a los dos en inglés y ellos oyen al cliente traducido. Por Meet cada uno manda un solo audio (la traducción al inglés), así que la voz original tiene que ir por otro lado: la sala.
- Protocolo: al conectar, la app manda `{"t":"hola","au":1}`. La voz va como `{"t":"au","s":<n>,"a":<base64 PCM16 16 kHz, 40 ms>}`, solo mientras hay voz (`Compuerta`: umbral 0,012, 3 trozos previos, 0,6 s de cola). El servidor (`servidor-sala/servidor.py` en la rama windows) tiene presupuesto aparte para `au` (2600 caracteres, 40 por segundo) y solo la reenvía a quien mandó `hola`: las versiones anteriores (máximo 4 KB por mensaje) no la reciben y siguen igual. No se guarda ni se registra.
- Quien escucha: cada compañero tiene su anillo (24 kHz, colchón 120 ms) que suena en los audífonos (`Compas.leerVoz`, nodo propio en Mac; mezcla en `_play` en Windows). La voz recibida cuenta como «compañero hablando» 0,6 s (`Compas.hablando`), y mientras `EchoGuard.teamActive` (Windows `from_team()`) la llamada se calla: Mac `AudioRing.setMuted` desde el `pump` (50 ms), Windows `Ducker.mute` (ciclo de 50 ms, lista de apps cada 1 s). En Mac esto exige la captura por proceso (macOS 14.2+); se fuerza aunque el volumen original esté al 100 %; sin ella se oye doble y queda en el registro.
- Menú de la sala: «Mandar mi voz original a la sala» (`voz_a_la_sala`) y «Oír a mis compañeros con su propia voz» (`voz_de_la_sala`), los dos activos por defecto; se aplican al reactivar la traducción.
- Pruebas: `--probar-filtros` suma 11 comprobaciones (compuerta, remuestreo, voz de compañero y silencio de la llamada); `--sala-probar ... emitir` manda 3 s de voz y `escuchar` exige recibirla. Probado Mac↔Windows contra un servidor local (`PUERTO=18080 python servidor.py` e `INTERPRETE_SALA_URL=ws://127.0.0.1:18080`). Sin probar: una reunión real en Meet.
