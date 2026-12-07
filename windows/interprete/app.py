"""Intérprete para Windows: ícono en la bandeja con el mismo menú que la app del Mac."""
import os
import sys
import threading
import time
import webbrowser

from . import audio, core, sala as salas
from .config import Config, carpeta, log

VERSION = "20261124a"
VOCES = [("Automática (la más rápida)", "auto"), ("Hombre (voz fija)", "hombre"), ("Mujer (voz fija)", "mujer")]
NIVELES = [("Apagada", 0.0), ("Muy baja", 0.05), ("Baja (recomendada)", 0.10), ("Media", 0.20),
           ("Alta", 0.40), ("Muy alta (reuniones con gente que habla español)", 0.70)]
CABLE_URL = "https://vb-audio.com/Cable/"


class App:
    def __init__(self):
        self.listen = None
        self.voice = None
        self.busy = False
        self.icon = None

    # Ícono ---------------------------------------------------------------------------------------------------

    def image(self, active=False):
        from PIL import Image, ImageDraw
        img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        d.ellipse((2, 2, 62, 62), fill=(255, 66, 0, 255))
        for x, h in ((18, 12), (27, 26), (36, 18), (45, 30)):       # onda de voz
            d.rounded_rectangle((x - 3, 32 - h // 2, x + 3, 32 + h // 2), radius=3, fill="white")
        if active:
            d.ellipse((42, 42, 62, 62), fill=(30, 200, 90, 255), outline="white", width=3)
        return img

    def refresh(self):
        if not self.icon:
            return
        on = self.listen is not None or self.voice is not None
        self.icon.icon = self.image(on)
        partes = []
        if self.listen:
            partes.append("escuchas en español")
        if self.voice:
            partes.append("te escuchan en inglés")
        self.icon.title = "Intérprete: " + (" y ".join(partes) if partes else "en espera")
        self.icon.update_menu()

    def notify(self, title, body):
        log(f"Aviso: {title}: {body}")
        try:
            self.icon.notify(body, title)
        except Exception:
            pass

    # Acciones ------------------------------------------------------------------------------------------------

    def _run(self, fn):
        """Las conexiones tardan un par de segundos: van en un hilo para no congelar el menú."""
        if self.busy:
            return
        self.busy = True

        def work():
            try:
                fn()
            except core.TranslateError as e:
                self.notify("Intérprete", str(e))
            except Exception as e:
                log(f"Error inesperado: {type(e).__name__}: {e}")
                self.notify("Intérprete", f"Algo falló: {str(e)[:120]}")
            finally:
                self.busy = False
                self.refresh()
        threading.Thread(target=work, daemon=True).start()

    def _need_key(self):
        if Config.api_key():
            return False
        self.ask_key()
        return not Config.api_key()

    def toggle_listen(self, *_):
        def go():
            if self.listen:
                s, self.listen = self.listen, None
                s.stop()
                return
            if self._need_key():
                return
            s = audio.Listen(on_stop=lambda m: self._stopped("listen", m))
            s.start()
            self.listen = s
            if not s.exclusive:
                self.notify("Traducción de lo que escucho", "Este Windows no permite separar el audio: usa audífonos y "
                            "ten presente que mientras suena la traducción no se traduce lo que digan encima.")
        self._run(go)

    def toggle_voice(self, *_):
        def go():
            if self.voice:
                s, self.voice = self.voice, None
                s.stop()
                return
            if audio.virtual_mic() is None:
                self.install_cable()
                return
            if self._need_key():
                return
            s = audio.VoiceOut(on_stop=lambda m: self._stopped("voice", m))
            s.start()
            self.voice = s
            self.notify("Te escuchan en inglés", f"Hablas por «{s.mic_name}». En la llamada elige como micrófono "
                        "«CABLE Output (VB-Audio Virtual Cable)».")
        self._run(go)

    def toggle_both(self, *_):
        def go():
            if self.listen or self.voice:
                for name in ("listen", "voice"):
                    s = getattr(self, name)
                    setattr(self, name, None)
                    if s:
                        s.stop()
                return
            if audio.virtual_mic() is None:
                self.install_cable()
                return
            if self._need_key():
                return
            l = audio.Listen(on_stop=lambda m: self._stopped("listen", m))
            l.start()
            self.listen = l
            v = audio.VoiceOut(on_stop=lambda m: self._stopped("voice", m))
            v.start()
            self.voice = v
            self.notify("Modo intérprete", "Tú escuchas en español y a ti te escuchan en inglés. En la llamada elige "
                        "como micrófono «CABLE Output (VB-Audio Virtual Cable)» y usa audífonos.")
        self._run(go)

    def _stopped(self, which, reason):
        setattr(self, which, None)
        self.notify("Intérprete se detuvo", reason)
        self.refresh()

    def install_cable(self, *_):
        webbrowser.open(CABLE_URL)
        self.notify("Falta el micrófono virtual", "Se abrió la página de VB-CABLE (gratis). Descárgalo, descomprime, "
                    "clic derecho en VBCABLE_Setup_x64 > Ejecutar como administrador, y reinicia el computador.")

    def ask_key(self, *_):
        """Ventana simple para pegar la clave de OpenAI. Se guarda solo en este computador."""
        done = threading.Event()

        def ui():
            try:
                import tkinter as tk
                from tkinter import simpledialog
                root = tk.Tk()
                root.withdraw()
                root.attributes("-topmost", True)
                v = simpledialog.askstring("Intérprete", "Pega la clave de OpenAI (empieza con sk-).\n"
                                           "Se guarda solo en este computador.", show="*", parent=root)
                root.destroy()
                if v and v.strip():
                    Config.update(openai_api_key=v.strip())
                    log("Clave de OpenAI guardada")
            except Exception as e:
                log(f"No pude mostrar la ventana de la clave: {e}")
            done.set()
        threading.Thread(target=ui, daemon=True).start()
        done.wait(300)

    # Sala de equipo ------------------------------------------------------------------------------------------

    def _ask(self, texto, inicial=""):
        """Ventana simple para escribir o copiar un texto. Devuelve lo escrito o None."""
        out = []
        done = threading.Event()

        def ui():
            try:
                import tkinter as tk
                from tkinter import simpledialog
                root = tk.Tk()
                root.withdraw()
                root.attributes("-topmost", True)
                out.append(simpledialog.askstring("Intérprete", texto, initialvalue=inicial, parent=root))
                root.destroy()
            except Exception as e:
                log(f"No pude mostrar la ventana: {e}")
            done.set()
        threading.Thread(target=ui, daemon=True).start()
        done.wait(300)
        return out[0] if out else None

    def _enter_room(self, codigo):
        Config.update(sala_codigo=codigo)
        salas.entrar(codigo, log=log)
        if self.listen:
            self.notify("Sala de equipo", "Para que la sala se aplique, detén y vuelve a activar la traducción.")
        self.refresh()

    def room_create(self, *_):
        codigo = salas.nuevo_codigo()
        self._enter_room(codigo)
        log(f"Sala creada: {salas.bonito(codigo)}")
        self._ask("Sala creada. Copia este código y pásaselo a tus compañeros que usan Intérprete.\n"
                  "Ellos lo pegan en «Sala de equipo > Unirme con un código».", salas.bonito(codigo))

    def room_join(self, *_):
        v = self._ask("Pega el código de sala que te pasó tu compañero:")
        if v is None:
            return
        codigo = salas.limpiar_codigo(v)
        if not codigo:
            self.notify("Sala de equipo", "Ese código no es válido. Son 8 letras y números, por ejemplo ABCD-2345.")
            return
        self._enter_room(codigo)
        self.notify("Sala de equipo", f"Entraste a la sala {salas.bonito(codigo)}.")

    def room_show(self, *_):
        s = salas.actual()
        if s:
            self._ask("Código de tu sala, para compartirlo:", salas.bonito(s.codigo))

    def room_leave(self, *_):
        self._enter_room("")
        self.notify("Sala de equipo", "Saliste de la sala.")

    def _room_title(self, _=None):
        s = salas.actual()
        if not s:
            return "Sala de equipo"
        if not s.conectada:
            return f"Sala de equipo: {salas.bonito(s.codigo)} (conectando…)"
        n = s.compas.conectados
        return f"Sala de equipo: {salas.bonito(s.codigo)} ({n} conectado{'s' if n != 1 else ''})"

    def open_log(self, *_):
        p = os.path.join(carpeta(), "interprete.log")
        if sys.platform == "win32":
            os.startfile(p)        # noqa
        else:
            webbrowser.open("file://" + p)

    def quit(self, *_):
        for s in (self.listen, self.voice):
            if s:
                s.stop()
        self.icon.stop()

    # Menú ----------------------------------------------------------------------------------------------------

    def menu(self):
        import pystray
        Item, Menu = pystray.MenuItem, pystray.Menu

        def set_cfg(key, value, live=None):
            def f(*_):
                Config.update(**{key: value})
                if live:
                    live(value)
                if key == "voz_traduccion" and self.voice:
                    self.notify("Voz de la traducción", "El cambio se aplica la próxima vez que actives la traducción de tu voz.")
            return f

        def choice(key, value):
            return lambda _: (abs(Config.get(key) - value) < 0.011) if isinstance(value, float) else Config.get(key) == value

        voces = Menu(*[Item(n, set_cfg("voz_traduccion", k), checked=choice("voz_traduccion", k), radio=True) for n, k in VOCES])
        propia = Menu(*[Item(n, set_cfg("mi_voz_original", v, lambda x: self.voice and self.voice.set_own_voice(x)),
                             checked=choice("mi_voz_original", v), radio=True) for n, v in NIVELES])
        original = Menu(*[Item(n, set_cfg("volumen_original", v, lambda x: self.listen and self.listen.set_original_volume(x)),
                               checked=choice("volumen_original", v), radio=True) for n, v in NIVELES])
        en = lambda _: salas.actual() is not None          # noqa: E731
        fuera = lambda _: salas.actual() is None           # noqa: E731
        hilo = lambda f: (lambda *_: threading.Thread(target=f, daemon=True).start())   # noqa: E731
        sala = Menu(
            Item("Crear una sala y copiar el código…", hilo(self.room_create), visible=fuera),
            Item("Unirme con un código…", hilo(self.room_join), visible=fuera),
            Item("Ver el código de mi sala…", hilo(self.room_show), visible=en),
            Item("Salir de la sala", self.room_leave, visible=en),
            Item("Mandar mi voz original a la sala", self.toggle_cfg("voz_a_la_sala"),
                 checked=lambda _: bool(Config.get("voz_a_la_sala"))),
            Item("Oír a mis compañeros con su propia voz", self.toggle_cfg("voz_de_la_sala"),
                 checked=lambda _: bool(Config.get("voz_de_la_sala"))),
            Item("Para reuniones donde varios usan Intérprete", None, enabled=False),
        )
        return Menu(
            Item(lambda _: "Detener el modo intérprete" if (self.listen and self.voice) else "Modo intérprete: traducir en los dos sentidos",
                 self.toggle_both, default=True),
            Item(lambda _: "Detener traducción de lo que escucho" if self.listen else "Traducir al español lo que escucho",
                 self.toggle_listen),
            Item(lambda _: "Detener traducción de mi voz" if self.voice else "Traducir mi voz al inglés para los demás",
                 self.toggle_voice),
            Menu.SEPARATOR,
            Item("Voz con que me escuchan", voces),
            Item("Mi voz original de fondo (para quien me escucha)", propia),
            Item("Volumen de la llamada original (para mí)", original),
            Item("No repetir lo que ya viene en español", self.toggle_echo,
                 checked=lambda _: bool(Config.get("no_repetir_mi_idioma"))),
            Item(self._room_title, sala),
            Menu.SEPARATOR,
            Item("Instalar el micrófono virtual (VB-CABLE)…", self.install_cable, visible=lambda _: audio.virtual_mic() is None),
            Item(lambda _: "Clave de OpenAI…" if Config.api_key() else "Poner la clave de OpenAI…",
                 lambda *_: threading.Thread(target=self.ask_key, daemon=True).start()),
            Item("Ver el registro", self.open_log),
            Item(f"Intérprete {VERSION}", None, enabled=False),
            Item("Salir", self.quit),
        )

    def toggle_cfg(self, key):
        def f(*_):
            Config.update(**{key: not Config.get(key)})
            if self.listen or self.voice:
                self.notify("Sala de equipo", "Para que el cambio se aplique, detén y vuelve a activar la traducción.")
            self.refresh()
        return f

    def toggle_echo(self, *_):
        Config.update(no_repetir_mi_idioma=not Config.get("no_repetir_mi_idioma"))
        if self.listen:
            self.notify("Intérprete", "El cambio se aplica la próxima vez que actives la traducción de lo que escuchas.")

    def run(self):
        import pystray
        if sys.platform == "win32":
            try:
                from . import volumen
                volumen.restore_saved()
            except Exception as e:
                log(f"Volumen: {e}")
        log(f"Intérprete {VERSION} iniciado (clave={'sí' if Config.api_key() else 'no'}, "
            f"micrófono virtual={'sí' if audio.virtual_mic() else 'no'}, captura por app={'sí' if audio.helper_path() else 'no'})")
        salas.al_cambiar = self.refresh
        codigo = salas.limpiar_codigo(Config.get("sala_codigo"))
        if codigo:
            salas.entrar(codigo, log=log)
        self.icon = pystray.Icon("Interprete", self.image(), "Intérprete: en espera", self.menu())
        self.icon.run(setup=self._ready)

    def _ready(self, icon):
        icon.visible = True
        if not Config.api_key():
            threading.Thread(target=self.ask_key, daemon=True).start()


def single_instance():
    """Una sola copia a la vez (dos copias se pisarían el micrófono virtual)."""
    if sys.platform != "win32":
        return True
    import ctypes
    ctypes.windll.kernel32.CreateMutexW(None, False, "Local\\InterpreteGoPoint")
    return ctypes.windll.kernel32.GetLastError() != 183      # ERROR_ALREADY_EXISTS


def main():
    a = sys.argv[1:]
    if a and a[0] == "--version":
        if sys.stdout:
            print(VERSION)
        return 0
    if a and a[0] == "--prueba":                 # pruebas sin bandeja: ver interprete/prueba.py
        sys.argv = [sys.argv[0]] + a[1:]
        from . import prueba
        prueba.main()
        return 0
    if not single_instance():
        return 0
    App().run()
    return 0
