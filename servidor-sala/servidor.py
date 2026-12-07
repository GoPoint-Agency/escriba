"""Sala de equipo de Intérprete: reenvía avisos cortos y la voz original entre las apps que comparten un código.

No guarda nada ni registra el contenido: solo cuenta conexiones. Cada mensaje que manda una app se
reenvía tal cual a las demás de la misma sala, con el número de quien lo mandó.

La voz original (`au`, trozos de 40 ms) solo se reenvía a las apps que avisaron al conectarse que la
entienden (`{"t":"hola","au":1}`): las versiones anteriores aceptan mensajes de hasta 4 KB y no la esperan.
Pasa de largo, sin guardarse ni escribirse en ningún registro.
"""
import asyncio
import json
import os
import re
import time

import websockets

PUERTO = int(os.environ.get("PUERTO", "8080"))
MAX_SALA = 8            # apps por sala
MAX_TOTAL = 300         # conexiones en total
MAX_BYTES = 700         # tamaño de un aviso
MAX_POR_SEG = 30        # avisos por segundo de una app
MAX_AU_BYTES = 2600     # tamaño de un trozo de voz (40 ms a 16 kHz en base64, con holgura)
MAX_AU_POR_SEG = 40     # trozos de voz por segundo de una app (25 es tiempo real)
RX_RUTA = re.compile(r"^/s/([A-Z0-9]{6,12})$")

salas = {}              # código -> {websocket: número}
total = 0


def log(texto):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), texto, flush=True)


voz = set()             # conexiones que entienden la voz original


async def avisar(sala, mensaje, menos=None, solo_voz=False):
    datos = json.dumps(mensaje, separators=(",", ":"))
    for ws in list(sala):
        if ws is not menos and (not solo_voz or ws in voz):
            try:
                await ws.send(datos)
            except Exception:
                pass


async def atender(ws):
    global total
    ruta = getattr(getattr(ws, "request", None), "path", None) or getattr(ws, "path", "")
    m = RX_RUTA.match(ruta.split("?")[0])
    if not m:
        await ws.close(4000, "ruta")
        return
    codigo = m.group(1)
    sala = salas.setdefault(codigo, {})
    if len(sala) >= MAX_SALA or total >= MAX_TOTAL:
        if not sala:
            salas.pop(codigo, None)
        await ws.close(4001, "llena")
        return
    numero = 1 + max(sala.values(), default=0)
    sala[ws] = numero
    total += 1
    log(f"entra: sala de {len(sala)}, {total} conexiones")
    try:
        await avisar(sala, {"t": "sala", "n": len(sala)})
        ventana, cuenta, cuenta_au = time.monotonic(), 0, 0
        async for crudo in ws:
            if not isinstance(crudo, str) or len(crudo) > MAX_AU_BYTES:
                continue
            ahora = time.monotonic()
            if ahora - ventana >= 1:
                ventana, cuenta, cuenta_au = ahora, 0, 0
            es_au = crudo.startswith('{"t":"au"')
            if es_au:
                cuenta_au += 1
                if cuenta_au > MAX_AU_POR_SEG:
                    continue
            else:
                cuenta += 1
                if cuenta > MAX_POR_SEG or len(crudo) > MAX_BYTES:
                    continue
            try:
                j = json.loads(crudo)
            except ValueError:
                continue
            if not isinstance(j, dict):
                continue
            t = j.get("t")
            if t == "hola":
                if j.get("au"):
                    voz.add(ws)
                continue
            if t == "au":
                if not es_au or not isinstance(j.get("a"), str):
                    continue
                await avisar(sala, {"t": "au", "de": numero, "s": j.get("s"), "a": j["a"]}, menos=ws, solo_voz=True)
                continue
            if t not in ("voz", "txt"):
                continue
            j["de"] = numero
            await avisar(sala, j, menos=ws)
    except websockets.ConnectionClosed:
        pass
    finally:
        sala.pop(ws, None)
        voz.discard(ws)
        total -= 1
        if sala:
            await avisar(sala, {"t": "sala", "n": len(sala)})
            await avisar(sala, {"t": "voz", "on": False, "de": numero})
        else:
            salas.pop(codigo, None)
        log(f"sale: quedan {total} conexiones")


async def main():
    async with websockets.serve(atender, "0.0.0.0", PUERTO, max_size=MAX_AU_BYTES + 100, ping_interval=20, ping_timeout=20):
        log(f"sala de Intérprete escuchando en {PUERTO}")
        await asyncio.Future()


if __name__ == "__main__":
    asyncio.run(main())
