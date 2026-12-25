# Entscheidungen (Kurzform)

Die ausführlichen Entscheidungen mit Begründung stehen in [`decisions.md`](decisions.md); dort ist die Quelle der Wahrheit. Hier nur je eine Zeile für den schnellen Einstieg.

| Datum | Entscheidung | Grund |
|---|---|---|
| 8.11.2026 | Eigener GRIB2-Dekoder statt eccodes | Wenige Schablonen, keine Definitionsdateien im Image |
| 11.12.2026 | Radar Deutschland: scheitert oder trödelt die WMS (nach 120 s), kommt der ganze Lauf aus den DWD-RV-Rohdaten (opendata, tar mit 25 ODIM-Dateien); gleiches Bild und Manifest, kein neuer Schalter | WMS-Totalausfall 11.12. (500/503, 12 bis 80 s), Radar stand still; die Rohdaten lagen unverändert bereit |
| 7.12.2026 | ICON-D2: CCSDS über libaec als Systembibliothek (Lino); Dreiecksgitter wird auf das bisherige 0,02°-Raster abgebildet; bz2-Weg entfernt | DWD liefert seit dem Umzug nur noch Dreiecksgitter mit CCSDS |
| 25.12.2026 | Speicherprüfung des Radar-Dienstes läuft in GitHub Actions unter Container-Limit mit erfundenen Daten (`tools/memory-check/`) | Am Mac keine Linux-Messung im Rahmen der Bauregeln; so wiederholbar ohne Server und ohne echte Daten |
