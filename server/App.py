"""Ventana simple para encender y apagar el servidor de notas.
Icono fijo (assets/icons/icono_256.png). Solo usa la libreria estandar.
"""
import os
import sys
import threading
import tkinter as tk
from pathlib import Path

import server

httpd = None

RED = "#c83c3c"
GREEN = "#2ea05a"


def resource(*parts):
    # dentro del .exe, los archivos empaquetados se extraen en sys._MEIPASS
    base = Path(getattr(sys, "_MEIPASS", Path(__file__).parent))
    return base.joinpath(*parts)


root = tk.Tk()
root.title("Servidor de notas")
root.geometry("320x240")
root.resizable(False, False)

def load_icon(name):
    try:
        return tk.PhotoImage(file=str(resource("assets", "icons", name)))
    except tk.TclError:
        return None  # sin icono, la ventana funciona igual


ICON_ON = load_icon("encender.png")
ICON_OFF = load_icon("apagar.png")

status = tk.Label(root, font=("Segoe UI", 16, "bold"))
info = tk.Label(root, font=("Segoe UI", 10))
clave = tk.Label(root, text=f"Clave de la app: {server.TOKEN}", font=("Segoe UI", 10, "bold"))
btn = tk.Button(root, font=("Segoe UI", 12), width=18)
folder = tk.Button(
    root, text="Abrir carpeta de notas",
    command=lambda: os.startfile(server.DIR),
)

status.pack(pady=(22, 2))
info.pack()
clave.pack(pady=(6, 0))
btn.pack(pady=10)
folder.pack()


def running():
    return httpd is not None


def refresh(msg=None):
    on = running()
    icon = ICON_ON if on else ICON_OFF
    if icon:
        root.iconphoto(True, icon)
    status.config(text="ENCENDIDO" if on else "APAGADO", fg=GREEN if on else RED)
    btn.config(text="Apagar" if on else "Encender")
    if msg:
        info.config(text=msg)
    elif on:
        info.config(text=f"IP para la app: {server.lan_ip()}")
    else:
        info.config(text="El celular no puede conectarse")


def start():
    global httpd
    try:
        httpd = server.Server(("0.0.0.0", server.PORT), server.H)
    except OSError:
        refresh(f"El puerto {server.PORT} esta ocupado")
        return
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    refresh()


def stop():
    global httpd
    if httpd:
        httpd.shutdown()
        httpd.server_close()
        httpd = None
    refresh()


def toggle():
    if running():
        stop()
    else:
        start()


def on_close():
    stop()
    root.destroy()


btn.config(command=toggle)
root.protocol("WM_DELETE_WINDOW", on_close)
refresh()
root.mainloop()