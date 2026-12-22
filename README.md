# Escriba e Intérprete

Dos apps gratuitas para la barra de menú del Mac, hechas por [GoPoint Agency](https://gopointagency.com/escriba). Salen del mismo código.

## Escriba: lo que escribe

- **Reuniones**: graba tu micrófono y el audio de la llamada por separado (Meet, Zoom, Teams o lo que suene en el Mac), transcribe y deja un Word con la transcripción y el audio en Google Drive o en Documentos. Con una clave de OpenAI suma resumen, acuerdos, tareas y nombres.
- **Que no se te olvide que está grabando**: mientras graba aparece una cápsula flotante con el tiempo, pausa y detener, a la vista en todos los escritorios y sobre las apps a pantalla completa (se arrastra a donde quieras y le pide a macOS no mostrarla al compartir pantalla). En la barra de menú el reloj va en una píldora roja (amarilla en pausa). La pausa no deja hueco: el audio y la transcripción siguen de corrido.
- **Si la llamada terminó y sigue grabando**: cuando los demás dejan de oírse por 10 minutos (y tú tampoco hablas), Escriba suena, avisa en la cápsula y manda una notificación con Seguir grabando y Detener. Si la app de la llamada (Meet, Zoom, Teams, WhatsApp u otra que tenía el micrófono abierto) ya lo soltó, nadie responde y no habla nadie por 20 minutos, detiene la grabación sola y quita el silencio del final. En una reunión presencial, o si la llamada sigue abierta, solo avisa. Necesita macOS 14.2 para saber qué app tiene el micrófono; antes, solo avisa. Se apaga desde el menú («Detener sola si la llamada terminó»). Tus dictados con ⌥, la música y los ruidos parejos no cuentan como voz.
- **Dictado**: mantén apretada la tecla ⌥ de la derecha, habla y suelta. El texto aparece donde está el cursor.
- **Dictado traducido**: con ⌥ y ⇧ de la derecha a la vez, dictas en español y el texto sale en inglés, portugués, alemán, francés, italiano, chino mandarín o coreano (se elige en el menú). Necesita una clave de OpenAI.

Transcribe con Whisper dentro del Mac (gratis, sin internet tras una descarga única de 550 MB) o con OpenAI.

## Intérprete: lo que habla

- **Escuchar en español**: lo que te dicen en inglés lo escuchas traducido, mientras el original baja de volumen.
- **Que te escuchen en inglés**: hablas en español y a la llamada llega tu voz traducida, por un micrófono virtual (BlackHole) que la app instala desde su menú.
- **Modo intérprete**: los dos sentidos a la vez.
- **No repetir lo que ya viene en español**: si alguien en la llamada ya habla en tu idioma, no se traduce ni se repite; se le oye tal cual.
- **Sala de equipo**: si varios en la misma reunión usan Intérprete (en Mac o en Windows), comparten un código y la traducción de uno no se la traducen de vuelta los demás. Solo viajan avisos de texto, nunca audio.

Usa `gpt-realtime-translate` de OpenAI con tu propia clave. Si Escriba ya tiene una clave puesta, Intérprete la usa.

Las dos apps conviven: si grabas una reunión con Escriba mientras Intérprete traduce, la grabación deja fuera la voz traducida y sigue tomando tu voz real.

## Instalar

En Terminal:

    curl -fsSL https://gopointagency.com/escriba/instalar.sh | bash

Esa línea instala Escriba. Intérprete todavía no tiene instalador público: se compila con `./build.sh interprete`.

Requisitos: macOS 13 o más nuevo, Intel o Apple Silicon. En Intérprete, bajar el volumen del original necesita macOS 14.2, y traducir tu voz necesita el micrófono virtual BlackHole, que la app instala desde su menú.

## Compilar

Solo hacen falta las Command Line Tools de Xcode:

    ./build.sh                          # compila, firma e instala las dos en ~/Applications
    ./build.sh escriba --no-install     # solo Escriba, en build/Escriba.app
    ./build.sh interprete --no-install  # solo Intérprete, en build/Interprete.app

Sin un archivo `.firma.local` las apps se firman sin identidad: funcionan, pero macOS vuelve a pedir los permisos al recompilar. Para firmar con una identidad propia, crea `.firma.local` con `KC` (llavero), `IDENT` (huella del certificado) y `CLAVE` (clave del llavero).

## Cómo está armado

| Carpeta | Qué tiene |
|---|---|
| `Sources/Comun` | Lo que comparten las dos: ajustes (`Config.swift`), audio, dispositivos de sonido y errores |
| `Sources/Escriba` | Menú, grabación y corte por silencios (`Session.swift`, `Track.swift`), transcripción local y por OpenAI, dictado (`Dictation.swift`) y el Word |
| `Sources/Interprete` | Menú, traducción de lo que escuchas (`Translator.swift`, `Feeder.swift`, `Playout.swift`), traducción de tu voz (`VoiceOut.swift`, `SystemTap.swift`) e instalación de BlackHole |
| `vendor/whisper` | whisper.cpp ya compilado (licencia MIT, ver `vendor/whisper/LICENSE`), solo lo usa Escriba |

Los ajustes viven en `~/Library/Application Support/Escriba/config.json` y `~/Library/Application Support/Interprete/config.json`, con su registro al lado (`escriba.log`, `interprete.log`). La clave de OpenAI se guarda ahí, nunca en el código.

Ajustes del aviso de grabación en `config.json` de Escriba: `aviso_flotante` (cápsula sí o no), `aviso_posicion` (dónde la dejaste), `aviso_silencio_min` (minutos de silencio para avisar, 10), `detener_silencio_min` (minutos sin voz para detener sola, 20) y `detener_sola`.

Pruebas sin abrir las apps: `Escriba --check`, `--transcribe <audio>`, `--probar-teclas`, `--dictar-traducido <audio> [idioma]`, `--probar-pausa`, `--probar-silencio`, `--probar-aviso [carpeta]` (imágenes de cada estado de la cápsula), `--apps-microfono` (qué apps tienen el micrófono abierto y si cuentan como llamada), `--captura-zona <x> <y> <ancho> <alto> <png>` (lo que vería alguien a quien le compartes la pantalla); prueba en vivo aislada: `open -n --env ESCRIBA_DIR=<carpeta> --env ESCRIBA_SIN_AVISOS=1 --env ESCRIBA_AUTOTEST_PAUSA=1 build/Escriba.app --args --autotest` (graba unos 20 s con una pausa de 6, procesa y se cierra); `Interprete --traducir <audio> [salida.wav] [idioma]`, `--simular <audio> <salida.wav> <idioma>`, `--probar-filtros`, `--sala-probar <código> <segundos> <escuchar|emitir>`.

## Privacidad

Con Whisper el audio no sale del Mac. Con una clave de OpenAI, el audio o el texto se envía a OpenAI con la cuenta de quien la puso. GoPoint no recibe audio, transcripciones ni datos de uso.

## Licencia

MIT. Se entrega tal como está, sin soporte garantizado.
