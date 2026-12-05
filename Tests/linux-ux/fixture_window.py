#!/usr/bin/env python3
"""Minimal X11 fixture window painted solid magenta (#CC2288) for outside-in UX capture checks."""

import signal
import sys
import tkinter as tk


def main() -> None:
    root = tk.Tk()
    root.title("Tilde UX Fixture")
    root.geometry("460x300+140+160")
    root.configure(bg="#cc2288")

    label = tk.Label(
        root,
        text="Tilde Linux UX Fixture",
        bg="#cc2288",
        fg="#ffffff",
        font=("DejaVu Sans", 16, "bold"),
    )
    label.pack(expand=True)

    signal.signal(signal.SIGTERM, lambda _sig, _frame: root.destroy())
    signal.signal(signal.SIGINT, lambda _sig, _frame: root.destroy())

    try:
        root.mainloop()
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
