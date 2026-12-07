# Entscheidungen (Kurzform)

Die ausführlichen Entscheidungen mit Begründung stehen in [`decisions.md`](decisions.md); dort ist die Quelle der Wahrheit. Hier nur je eine Zeile für den schnellen Einstieg.

| Datum | Entscheidung | Grund |
|---|---|---|
| 8.11.2026 | Eigener GRIB2-Dekoder statt eccodes | Wenige Schablonen, keine Definitionsdateien im Image |
| 7.12.2026 | ICON-D2: CCSDS über libaec als Systembibliothek (Lino); Dreiecksgitter wird auf das bisherige 0,02°-Raster abgebildet; bz2-Weg entfernt | DWD liefert seit dem Umzug nur noch Dreiecksgitter mit CCSDS |
