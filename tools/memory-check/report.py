"""Draws one picture from the memory check results: `report.py RESULTS_DIR OUT.png` (needs matplotlib and pillow).

RESULTS_DIR holds one folder per run with memory.csv, state.txt, label.txt (German, the picture is read by people) and radar.webp.
"""
import csv
import sys
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
from PIL import Image

runs = sorted(p for p in Path(sys.argv[1]).iterdir() if (p / "memory.csv").exists())
figure, axes = plt.subplots(len(runs), 2, figsize=(12, 3.6 * len(runs)), width_ratios=[3, 1], squeeze=False)
for (left, right), run in zip(axes, runs):
    rows = list(csv.DictReader((run / "memory.csv").open()))
    state = (run / "state.txt").read_text()
    limit = int((run / "limit.txt").read_text())
    dead = "oomkilled=true" in state or "running=false" in state
    seconds = [int(r["seconds"]) / 60 for r in rows]
    left.plot(seconds, [float(r["current_mb"]) for r in rows], label="belegter Speicher (Punkte = Messungen)", marker=".")
    left.plot(seconds, [float(r["peak_mb"]) for r in rows], linestyle=":", label="Höchstwert")
    left.axhline(limit, color="red", linestyle="--", label=f"Grenze {limit} MB")
    peak = max((float(r["peak_mb"]) for r in rows), default=0)
    verdict = "ABGESTÜRZT (Speicher voll)" if dead else f"läuft, Höchstwert {peak:.0f} MB"
    before = run.name == "before-fix"
    if seconds and seconds[-1] < 8:  # the sampling stopped early: say so instead of letting the short axis pass as a full run
        verdict += f" (nur {seconds[-1]:.0f} Minuten gemessen)"
    left.set_title(f"{(run / 'label.txt').read_text().strip()}: {verdict}", color="red" if dead else "black" if before else "green",
                   fontsize=11)
    left.set_ylim(0, limit * 1.15)
    left.set_xlabel("Minuten")
    left.set_ylabel("MB")
    left.legend(loc="lower right", fontsize=8)
    right.axis("off")
    if (run / "radar.webp").exists():
        right.imshow(Image.open(run / "radar.webp").convert("RGBA"))
        right.set_title("Radarbild vom Dienst (erfundene Daten)", fontsize=9)
    else:
        right.text(0.5, 0.5, "kein Radarbild\nabrufbar", ha="center", va="center", color="red")
figure.suptitle("Hier prüfen: Bleibt der Radar-Dienst unter der Speichergrenze und liefert er weiter ein Bild?\n"
                "Kurzer Test mit erfundenen Daten: Der Zwischenspeicher füllt sich nur wenig; der Absturz vom 18.11. "
                "tritt darin auch beim alten Stand nicht auf.", fontsize=11)
figure.tight_layout()
figure.savefig(sys.argv[2], dpi=110)
