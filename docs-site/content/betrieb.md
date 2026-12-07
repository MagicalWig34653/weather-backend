# Betrieb und Fehlersuche

Service-Namen bei Standard-Stack `radar`: `radar_radar` (API und Ingest) und `radar_migrate` (Einmal-Dienst). Bei anderem `RADAR_STACK` entsprechend `<stack>_radar`.

## Kommandos

```sh
docker service ls                                          # Replikate, z. B. 2/2
docker service ps radar_radar --no-trunc                   # Tasks, Fehlermeldungen, Neustarts
docker service logs radar_radar --tail 50                  # Lauf-IDs und Fehlerklassen
docker service logs radar_migrate --tail 50                # Ausgabe des letzten Migrationsjobs
docker service inspect radar_radar --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'   # laufendes Image
docker service inspect radar_radar --format '{{.UpdateStatus.State}} {{.UpdateStatus.Message}}'
curl -i http://127.0.0.1:38090/healthz
curl -i http://127.0.0.1:38090/v1/radar/latest.json
```

Der Radar-Dienst führt keine Zugriffsprotokolle und speichert keine IP-Adressen oder Abfragedetails; seine Logs enthalten nur Lauf-IDs und Fehlerklassen. Ob der vorgeschaltete Reverse Proxy Zugriffe protokolliert, bestimmt der Betreiber (siehe Installation, Schritt 6).

## Typische Fehlerbilder

| Symptom | Ursache und Abhilfe |
|---|---|
| `No such image` oder `pull access denied` in `docker service ps --no-trunc` | Das GHCR-Paket `weather-backend-radar` ist noch privat oder das Tag existiert nicht. Paket auf öffentlich stellen; Tag prüfen (`--tag`). Der Stack wird mit `--resolve-image never` deployt, der Pull passiert auf dem Knoten. |
| `secret not found` | Das Secret fehlt oder `DB_PASSWORD_SECRET` in der `.env` nennt einen anderen Namen. `docker secret ls`; Secret anlegen: `printf '%s' "$DB_PASSWORT" \| docker secret create showernow_db_password -`. |
| Migrationsjob scheitert („Migration failed“) | Datenbank nicht erreichbar (Host, Port, Firewall, vom Swarm-Knoten aus), falsche Zugangsdaten oder fehlende Rechte. Der Benutzer braucht `SELECT`, `INSERT`, `UPDATE`, `DELETE` **und `CREATE`**. Ursache in `docker service logs radar_migrate` und `docker service ps radar_migrate --no-trunc`. Ein fehlgeschlagener Job verhindert den Rollout; die alten Replikate laufen weiter. |
| Replikate starten nicht, Healthcheck schlägt fehl | `docker service ps radar_radar --no-trunc` und Logs ansehen. Der Healthcheck (`/healthcheck.sh`, bash über `/dev/tcp` auf Port 8080, `/healthz`) prüft nur Liveness. Typisch: ungültige Konfiguration (z. B. `RETENTION_RUNS` unter 15, `FETCH_WORKERS` außerhalb 1 bis 6, `DB_POOL_SIZE` außerhalb 1 bis 10). `/healthz` antwortet 503 `stale`, wenn die Ingest-Schleife nicht mehr lebt. |
| `exec format error` oder Task startet nicht auf einem Knoten | Architektur passt nicht. Das Image ist als Multi-Arch-Manifest (amd64, arm64) veröffentlicht; ältere oder lokal gebaute Images enthalten womöglich nur eine Architektur. Tag prüfen. |
| `latest.json` bleibt 404 | Noch kein Lauf veröffentlicht (nach dem Start dauert es einige Minuten), oder der Ingest scheitert (DWD-Fehler, Datenbank). Logs auf Fehlerklassen prüfen. Ein Lauf wird erst nach allen 25 Slots veröffentlicht. |
| `latest.json` wird älter als 20 Minuten | `generated_at` prüfen. Die App fällt dann auf den DWD-Direktweg zurück. Ursache im Ingest-Log suchen (DWD nicht erreichbar, `InvalidDimensionValue`-Serien, Datenbank). |
| Update bricht mit „rollout did not succeed“ ab | Swarm rollt selbst zurück; `update.sh` stellt die `.env` wieder her. Ursache wie bei „Replikate starten nicht“. |
| `docker config create` schlägt fehl: Konfiguration existiert („deployment-lock“) | Siehe nächster Abschnitt. |

## Diagnose: `GET /v1/status` und „Ebenen 404“

`GET /v1/status` (intern/Betreiber, `Cache-Control: no-store`, keine Geheimnisse, keine Nutzerdaten) liefert JSON: `revision` (Commit des Images oder `null`), `push` (nur Boolean), `now` und je Ebene (`radar`, `pressure`, `pressure_eu`, `lightning`, `clouds`, `cloudmask`, `cloudmask_vis`, `cloudmask_vis_eu`) `enabled`, `has_data` und bei Daten `latest_run` und `published_at`. `/healthz` bleibt unverändert (`ok`/`stale`). Ein `404` auf `/v1/layers/<ebene>/latest.json` bedeutet entweder „Ebene nicht aktiviert“ (`enabled: false`) oder „noch keine Daten“ (`enabled: true`, `has_data: false`); ein Image ohne `/v1/status` antwortet dort `404` und ist zu alt.

```sh
curl -s http://127.0.0.1:38090/v1/status
```

Die Umgebungsvariable `LAYERS` (kommagetrennt aus `pressure`, `pressure_eu`, `lightning`, `clouds`, `cloudmask`, `cloudmask_vis`, `cloudmask_vis_eu`; `radar` läuft immer) schaltet die Zusatzebenen ein; ohne sie ist nur das Radar aktiv und jede Ebenen-Route antwortet `404`. Zugehörige Stellschrauben: `PRESSURE_FORECAST_HOURS`, `PRESSURE_RETENTION_RUNS`, `PRESSURE_EU_FORECAST_HOURS`, `LAYER_PAUSE_SECONDS`; die Vergangenheit aller Ebenen steuert `HISTORY_HOURS` (48 oder 72, siehe unten; die Einstellungen je Ebene `*_HISTORY_HOURS` sind seit 19.11.2026 ohne Wirkung) (siehe `.env.example`). Temperatur/Feuchte: `LAYERS` darf zusätzlich `temperature` enthalten (siehe Abschnitt "Temperatur- und Feuchtekarte aktivieren"). Interne Speicher-IDs (`temperature_wms`, `*_d2`) sind **keine** gültigen Werte: der Server lehnt sie beim Start ab (Fehler `LAYERS: 'temperature_wms' is an internal layer id; use 'temperature'`); `settings.sh` bietet sie nicht an, das Dashboard speichert sie nicht (ein bereits gespeicherter ungültiger Dashboard-Wert wird beim Start mit Warnung ignoriert).

**Konfigurationsprüfung vor dem Update:** `update.sh` führt vor Migration und Rolling Update `docker run --rm --network none <neues Image> check-config` mit den Werten der `.env` aus (`radar check-config`: gleicher Lader und gleiche Regeln wie `serve`, ohne Datenbank, Netz und Secrets). Lehnt das neue Image die Konfiguration ab, bricht `update.sh` ab, bevor `.env`, Migration oder Stack angefasst werden. Hintergrund (8.11.2026): der Migrationsdienst behält die Umgebung des zuletzt deployten Stacks (nur `--image` wechselt), eine geänderte `.env` wirkt erst beim anschließenden `docker stack deploy`; ein ungültiger Wert fiel deshalb erst im Rollout auf (Rollback). **Umgebung des Migrationsjobs (seit 8.11.2026):** `swarm-deploy.sh` rendert vor dem Migrationslauf den neuen Stack (`docker stack config` mit denselben Dateien und der `.env`) und setzt die Umgebung von `<stack>_migrate` per `--env-add`/`--env-rm` auf genau diese Werte; der Job läuft also immer mit der effektiven Konfiguration der neuen `.env`, nicht mit der eines früheren (auch zurückgerollten) Deployments. Schlägt `docker stack config` fehl (sehr altes Docker), warnt das Skript und der Job behält seine alte Umgebung; dann ggf. von Hand `docker service update --env-add KEY=WERT <stack>_migrate`. Der Dashboard-Dienst erhält seine Umgebung vollständig durch das abschließende `docker stack deploy` (ein `--image`-Reparaturupdate ändert die Umgebung nicht). Überspringen nur mit `--skip-config-check`; Images ohne den Befehl (älter) werden mit Hinweis übersprungen: `update.sh` startet dafür zuerst eine Probe ohne Umgebungswerte (ein älteres Image lädt die Konfiguration vor dem Befehl und würde sonst mit den echten Werten fälschlich z. B. `PUSH_ENABLED=true needs APNS_KEY_FILE ...` melden). Der Check prüft Werte und Wertebereiche aus der `.env`; `APNS_KEY_FILE` (`/run/secrets/apns_key`) und das DB-Passwort sind Swarm-Secrets, die erst im Service existieren, und werden nicht geprüft (Vorhandensein der Secrets prüft `swarm-deploy.sh`).

**APNs-Secret immer Pflicht (seit 13.11.2026):** `stack.yaml` hängt das Secret `showernow_apns_key` (Name über `APNS_KEY_SECRET`) immer ein, auch mit `PUSH_ENABLED=false`. Fehlt es, brechen `update.sh` und `swarm-deploy.sh` vor jeder Änderung mit dem `docker secret create`-Befehl ab. Bestehende Installationen ohne Push legen vor dem nächsten Update einmal einen Platzhalter an: `printf 'placeholder, no APNs key\n' | docker secret create --label showernow.placeholder=true showernow_apns_key -` (Details: Installation, Abschnitt APNs-Secret).

Symptom „Ebenen 404“, mögliche Ursachen in dieser Reihenfolge prüfen:

1. **`LAYERS` fehlt in der `.env`** auf dem Server oder die `.env` wurde nicht übernommen: `grep ^LAYERS .env`. `update.sh` und `swarm-deploy.sh` lesen nur diese Datei; `.env.example` wirkt nicht. Ältere `setup.sh --reconfigure`-Läufe schrieben die `.env` ohne `LAYERS` neu; neuere Skripte übernehmen die Zeile (`update.sh --pull-scripts` holt sie).
2. **Gleicher Image-Tag:** `update.sh` tut bei unverändertem Tag nichts. Geänderte `.env` oder `stack.yaml` brauchen `update.sh --force` (neue Skripte: `--pull-scripts --force`).
3. **Image zu alt:** das laufende Image kennt `LAYERS` noch nicht (Ebenen seit Commit 37e5f2e) oder `/v1/status` fehlt. `docker service ps radar_radar` zeigt das Tag; `update.sh` auf das neueste `sha-`-Tag.
4. **Migration oder Datenbankrechte:** Migration `004` (Ebenen), `005` und `006` (`ALTER` auf `push_sub`) laufen im Migrationsjob; fehlen `CREATE`/`ALTER`, scheitert er und der Rollout bleibt aus (`docker service logs radar_migrate`).
5. **Aktiviert, aber noch keine Daten:** `enabled: true`, `has_data: false`. Die erste Veröffentlichung folgt nach einigen Minuten; sonst Ingest-Log auf Fehlerklassen prüfen (Quelle DWD/EUMETSAT nicht erreichbar, schwarze Kacheln werden nie veröffentlicht).

## Historie nachholen (Backfill)

Nach dem ersten Start mit `HISTORY_HOURS=48` fehlen die 576 Analysebilder der letzten 48 Stunden. Ein Replikat holt sie nach. Rechnung: 576 Slots, etwa ein Drittel der Antworten ist der XML-Fehler, also rund 850 Requests einmalig. Bei höchstens 20 Requests pro Minute dauert das etwa 45 bis 60 Minuten (jeder Durchlauf pausiert zusätzlich 10 s). Danach fällt nur noch pro 5-Minuten-Lauf ein Slot an, der ohnehin vom regulären Lauf stammt. Fortschritt: Logzeile `history backfill: stored N, failed N, missing N`; `history.json` zeigt die gefüllten Slots (Lücken sind erlaubt).

| Fehlerbild | Ursache und Abhilfe |
|---|---|
| `missing` sinkt nicht | Meist DWD-Fehler: nach 6 Fehlern in Folge pausiert das Nachholen 5 Minuten. Slots, die 4-mal scheitern, werden nicht weiter versucht. |
| Kein Log vom Backfill | Ein anderes Replikat ist Leader (Lease 3 Minuten); bei dessen Ausfall übernimmt ein anderes. |
| Zeitwerte älter als etwa 90 Stunden | Der DWD liefert sie nicht mehr; deshalb ist `HISTORY_HOURS` auf 72 begrenzt. |
| Ebene zeigt weniger Vergangenheit als `HISTORY_HOURS` | Die Quelle liefert nicht so weit zurück (Tabelle unten) oder das Nachholen läuft noch. `latest.json` der Ebene nennt es: `history.oldest`, `history.gaps`. Lücken werden nie gefüllt oder interpoliert. |

## Eine Dauer für alle Karten (`HISTORY_HOURS` 48 oder 72)

Seit dem 19.11.2026 bestimmt **eine** Einstellung die Vergangenheit aller Karten: `HISTORY_HOURS`, nur `48` (Standard) oder `72`, live im Dashboard änderbar. Sie gilt für Aufnahme (Nachholen), Aufbewahrung und die im Manifest abrufbare Historie von Radar Deutschland, `radar_eu`, `radar_world`, Blitze, Wolken, Wolkenmaske und sichtbarem Kanal (je beide Gebiete) sowie für die vergangenen Zeitpunkte der Modellkarten (Luftdruck, Temperatur, Taupunkt, Feuchte). Die Vorhersagehorizonte bleiben getrennt.

- **Alte Variablen:** `LIGHTNING_/CLOUDS_/CLOUDMASK_/CLOUDMASK_VIS_/CLOUDMASK_VIS_EU_/RADAR_EU_/RADAR_WORLD_HISTORY_HOURS` sind ohne Wirkung. Eine vorhandene `.env` startet unverändert; der Dienst warnt beim Start (`<NAME> is ignored: HISTORY_HOURS (48 or 72) sets the history of all maps`), ebenso `radar check-config` und `settings.sh --check`. Ein alter `HISTORY_HOURS`-Wert zwischen 1 und 72 (bis 18.11.2026 gültig) wird auf 48 bzw. 72 aufgerundet und gemeldet.
- **Wechsel 72 auf 48:** Das Manifest listet sofort nur noch 48 Stunden; ältere Bilder löscht die Aufbewahrung beim nächsten Lauf (Radar nach jedem Lauf, Ebenen nach jedem Durchgang). Bilder innerhalb der 48 Stunden bleiben unverändert.
- **Wechsel 48 auf 72:** Fehlende Bilder holt der Dienst nach, soweit die Quelle sie liefert (neueste zuerst, höchstens 8 Slots je Durchgang und Ebene, Radar Deutschland höchstens 20 Abrufe je Minute). Vorhandene Bilder werden nicht erneut geladen.
- **Lücken:** Was die Quelle nicht (mehr) liefert, bleibt eine Lücke. Das Manifest listet nur vorhandene Slots (keine Platzhalter) und meldet im Block `history` die Soll-Dauer, den ältesten vorhandenen Zeitpunkt und die Lücken (siehe API).

**Wie weit die Quellen zurückreichen** (öffentliche Abfragen am 19.11.2026, einzelne kleine Anfragen; die Quellen können das ändern):

| Ebene | Quelle | Rückwärts verfügbar | Folge bei 72 h |
|---|---|---|---|
| Radar Deutschland | DWD-WMS `dwd:Niederschlagsradar` | etwa 90 h (95 h: Fehler) | vollständig |
| Blitze | DWD-WMS `dwd:Blitzdichte` | **etwa 24 h** (23 h ok, 24 h `InvalidDimensionValue`) | nur die letzten 23 h, der Rest bleibt Lücke (fest im Katalog: `sourceHistoryHours` 23; ältere Slots werden nicht angefragt) |
| Wolken, Wolkenmaske, sichtbarer Kanal | EUMETView | mindestens 70 h (Kleinbild-Abfragen), Capabilities nennen Archive seit 2020/2024 | vollständig erwartet; große Bilder (2048 px) nicht rückwirkend geprüft |
| `radar_eu` | OPERA, Ausweich-Bucket | mindestens 168 h, 240 h nicht mehr; der Haupt-Bucket lieferte am 19.11. gar keine Datei | vollständig über den Ausweich-Bucket (Wechsel nach 3 Fehlschlägen in Folge, wie bisher) |
| `radar_world` | NOAA RRQPE (S3) | mindestens 30 Tage; ältere Slots oft nur in niedrigerer Stufe (die beste vorhandene wird genommen) | vollständig |
| Modellkarten (Luftdruck, Temperatur, Feuchte) | eigene frühere Läufe | **kein Nachholen**: die Vergangenheit baut sich ab dem Deploy auf (je Lauf bleiben die Zeitpunkte, für die er der aktuelle war) | nach 72 h Laufzeit vollständig; vorher Lücke am Anfang |

**Datenmenge (Schätzung, nicht gemessen; Slotgrößen aus früheren Einzelmessungen 30.10. bis 18.11.2026):** Slots je Ebene bei 72 h / 48 h: Radar Deutschland 864 / 576, `radar_eu` 865 / 577, `radar_world` 433 / 289, Blitze 277 / 277 (Quelle), Wolken und sichtbarer Kanal je 433 / 289, Wolkenmaske 289 / 193. Größen: Radar 6 bis 29 KB, `radar_eu` etwa 158 KB, `radar_world` etwa 111 KB, sichtbarer Kanal Deutschland 40 bis 400 KB, **sichtbarer Kanal Europa 550 KB bis 1,2 MB**, Wolken und Wolkenmaske nicht gemessen (Annahme 20 bis 150 KB). Damit liegt die Datenbank mit allen Ebenen bei etwa 0,5 bis 1 GB bei 72 h gegenüber etwa 0,33 bis 0,65 GB bei 48 h (vorher: Radar 48 h und die Ebenen 3 bis 24 h, zusammen unter 0,1 GB). Den größten Anteil hat `cloudmask_vis_eu` (bei 72 h etwa 240 bis 520 MB). Einmaliger Abruf beim ersten Mal mit 72 h: `radar_eu` etwa 3,5 GB Eingang (865 Dateien à etwa 4 MB), `radar_world` etwa 2,3 GB (433 Dateien à 5,4 MB); die Erstbefüllung dauert Stunden (siehe Status). Der Bildcache im Speicher wächst **nicht** mit der Historie: `CACHE_MAX_MB` bleibt die Obergrenze, Slots werden bei Bedarf aus der Datenbank gelesen; die Manifeste sind mit rund 90 KB je Ebene und 5 s Zwischenspeicher klein.

## Deployment-Sperre hängt

`deploy/swarm/swarm-deploy.sh` legt vor jedem Deployment die Swarm-Config `<stack>_deployment-lock` an (bei Standard-Stack `radar_deployment-lock`) und entfernt sie am Ende wieder. Sie bleibt absichtlich stehen, wenn der Migrationszustand unklar ist, zum Beispiel nach „Migration timeout“ (der Job brauchte länger als etwa 240 s) oder wenn das Skript hart beendet wurde. Meldung: „Migration state uncertain; deployment lock retained“. Neue Deployments starten dann nicht.

1. Prüfen, ob noch ein Migrationstask läuft: `docker service ps radar_migrate --no-trunc` und `docker service logs radar_migrate --tail 50`.
2. Erst wenn der Task beendet ist (`Complete` oder `Failed`) und der Datenbankzustand geklärt ist, die Sperre entfernen:

```sh
docker config ls --filter name=radar_deployment-lock
docker config rm radar_deployment-lock
```

3. Update erneut starten (`deploy/swarm/update.sh`, bei Bedarf mit `--pull-scripts` für aktuelle Skripte; bei nicht geändertem Tag mit `--force`).

Die Migrationen sind additiv und über den Advisory-Lock `showernow_migrate` gegen parallele Läufe geschützt.

## Temperatur- und Feuchtekarte aktivieren

Alles ist standardmäßig aus: ohne `temperature` in `LAYERS` und mit `TEMP_SOURCE=off` antworten `/v1/layers/temperature|dewpoint|humidity/…` mit `404`, es gibt keinen DWD-Abruf (Vertrag und Manifest: API-Referenz "Temperatur- und Feuchtekarten"). Reihenfolge (Entscheidung 8.11.2026):

1. Image ausrollen, Einstellungen unverändert (keine Wirkung, keine Migration: `layer` ist `VARCHAR(16)`, interne IDs höchstens 15 Zeichen).
2. `LAYERS=...,temperature` setzen (Neustart nötig) und `TEMP_SOURCE=wms` (live, auch im Dashboard): nur Temperatur, 49 `GetMap` je Lauf, 6-stündlich, **etwa 200 Abrufe am Tag** beim DWD (sequentiell, Pause `LAYER_PAUSE_SECONDS`), kleiner Speicher (49 Bilder zu 20 bis 30 KB je Lauf, 2 Läufe).
3. Später `TEMP_SOURCE=icon_d2` (Paket P4, umgesetzt, nicht deployt; Image mit `libaec0` nötig, also Neuaufbau und normaler Deploy `update.sh`, keine Migration): Standard `TEMP_D2_PARAMS=td_2m` (Taupunkt zuerst, relative Feuchte mit `relhum_2m` zuschaltbar, nicht Standard), Takt der ICON-D2-Läufe `TEMP_D2_RUN_INTERVAL_HOURS=6` (Standard) oder `3`. Last beobachten (`ingest_lag`, `ingest_dur`); bei zu großer Last zurück auf `wms` oder `off`, **ohne App-Update**.

ICON-D2 im Betrieb: je Ebene (`temperature_d2`, `dewpoint_d2`, `humidity_d2`) prüft der Leader je Takt (Abfrage alle 10 min, Läufe alle `TEMP_D2_RUN_INTERVAL_HOURS`) zuerst das Verzeichnis-Listing bei `opendata.dwd.de` und lädt erst bei vollständigen 49 Dateien (Stunde 0 bis 48) nacheinander mit `LAYER_PAUSE_SECONDS` Pause, je Datei etwa 0,8 MB (`/weather/nwp/v1/m/icon-d2/`, Dreiecksgitter, CCSDS). Einmal je Prozess kommen `CLAT`/`CLON` dazu (je 0,6 MB) für die Abbildung auf das 0,02°-Raster (Tabelle etwa 22 MB im Speicher). **Last je Lauf:** je Variable etwa 36 bis 40 MB; bei 6-h-Takt (4 Läufe/Tag) mit `t_2m` + `td_2m` etwa 0,3 GB/Tag, mit allen drei etwa 0,45 GB/Tag, bei 3 h doppelt. **CPU je Slot unter 1 s (Release), je Lauf und Variable unter 1 min plus Download; Speicher je Lauf und Variable etwa 3,3 MB (2 Läufe in `layer_slot`).** Fehlerbild: Klasse `unavailable` = Lauf noch nicht vollständig (normal in den ersten 80 min), `invalid` = Datei weicht vom erwarteten Format ab (Schablone/Gitter/Wertebereich geändert: Lauf wird nicht veröffentlicht, nach `TEMP_D2_MAX_AGE_HOURS` liefert `temperature` den WMS-Warmstand, `dewpoint`/`humidity` antworten `404`). Zähler: `ingest_run <id>:ok|missed|error`, `ingest_lag`, `ingest_dur`.

Einstellungen: `TEMP_SOURCE` (`off`/`wms`/`icon_d2`, live), `TEMP_D2_PARAMS` (live), `TEMP_FALLBACK_WARM` (Standard `true`: bei `icon_d2` läuft die WMS-Temperatur als Warmstand weiter und springt ein), `TEMP_D2_MAX_AGE_HOURS` (Standard 7, live), `TEMP_D2_RUN_INTERVAL_HOURS` (Standard 6, live), `TEMP_WMS_LAYER` (Standard `dwd:Icon-eu_reg00625_fd_gl_T` mit Stil `tkb`, Rückfall `dwd:Icon_reg025_fd_sl_T2M`, Neustart; nicht mitten im Lauf wechseln, ein Lauf mischt sonst zwei Layer). `TEMP_SOURCE` wird je Ingest-Takt gelesen: `off` beendet Abrufe sofort, bereits gespeicherte Daten werden nicht mehr ausgeliefert. Fehlersuche: `GET /v1/status` führt `temperature`/`dewpoint`/`humidity` mit `enabled` (Schalter) und `has_data` (frischer Lauf der aktiven Quelle); `enabled: false` heißt `LAYERS` ohne `temperature`, `TEMP_SOURCE=off` oder (Taupunkt/Feuchte) Quelle ohne diese Größe.

### Rollout-Checkliste Temperatur und Feuchte

Lokal geprobt (8.11.2026, Release-Image aus sauberer `git archive`-Kopie, Wegwerf-MariaDB, kein Produktivserver):

1. [ ] `update.sh` mit neuem Image, `.env` unverändert (`TEMP_SOURCE` nicht gesetzt = `off`). Erwartung: `GET /v1/layers/temperature|dewpoint|humidity/latest.json` alle `404`, kein DWD-Abruf.
2. [ ] `LAYERS=radar,...,temperature` (öffentliche ID, nie `temperature_wms`) in `.env`, `TEMP_SOURCE=wms` (Dashboard live). Neustart per `update.sh`. Erwartung nach ca. 2 min: nur `temperature` mit Manifest `source=wms`, `legend`, 49 Slots; `dewpoint`/`humidity` `404`. Last: etwa 200 DWD-Abrufe/Tag.
3. [ ] `TEMP_SOURCE=icon_d2` (live). Erwartung nach ca. 2 min (erster Lauf): `temperature` mit `source=icon_d2`, `scale=t2m-d2-v1`, ohne `legend`, 49 Slots, 1024 x 1311 Pixel; `dewpoint` (`td-d2-v1`) ebenfalls; `humidity` (`rh-d2-v1`) nur mit `TEMP_D2_PARAMS=td_2m,relhum_2m`. Mit `TEMP_FALLBACK_WARM=true` (Standard) läuft die WMS-Temperatur als Warmstand weiter.
4. [ ] Beobachten (24 h): `GET /v1/status` (`has_data`, `latest_run`), Zähler `ingest_run` (`ok`/`missed`/`error`), `ingest_lag`, `ingest_dur` (Messwert lokal: unter 2 min je Ebene), Speicher und CPU der Replikate (Messwert lokal: Spitze etwa 140 MiB für den ganzen Dienst während des Laufs mit drei D2-Ebenen), Dashboard-Befunde.
5. [ ] Rückfall ohne App-Update: `TEMP_SOURCE=wms` (Dichte-/Last-Problem; Taupunkt/Feuchte antworten sofort `404`) oder `off` (alles `404`, App blendet die Ebenen aus). Probe: Fällt ICON-D2 aus (DWD nicht erreichbar, Lauf älter als `TEMP_D2_MAX_AGE_HOURS`), liefert `temperature` mit `source=wms` samt `legend`, `dewpoint`/`humidity` `404`.

**Gemessen lokal (arm64, Docker 29.5, ein ICON-D2-Lauf `06Z`, `t_2m` + `td_2m` + `relhum_2m` = 147 Dateien, `LAYER_PAUSE_SECONDS=1`):** alle drei Ebenen veröffentlicht nach unter 2 Minuten (`ingest_dur` Klasse `lt2m`), Spitzen-RAM laut `docker stats` 138 MiB (cgroup-Spitze 162 MB, gesamter Dienst inklusive Radar und WMS), CPU-Zeit des Containers über den gesamten Test (Radar, 49 WMS-Bilder, drei D2-Läufe) 43 s. Bilder 1024 x 1311, WebP: Temperatur 76 KB, Taupunkt 62 KB, Feuchte 83 KB je Slot; Stichprobe jedes 7. Pixels gegen `scales-v1.json`: 100 % exakte Bandfarben, kein Pixel außerhalb der Palette. Die Messung ist ein einzelner Lauf auf einem Laptop; auf dem Swarm mit Replikaten, DB-Last und Netz erneut beobachten (Punkt 4).

**Gemessen lokal nach dem DWD-Umzug (7.12.2026, arm64, ein Lauf `06Z`, drei D2-Ebenen, Standardpause):** alle drei nach etwa 2,5 min veröffentlicht, cgroup-Spitze 140 MB (ganzer Dienst), WebP-Kacheln 53 bis 70 KB.

## Amtliche Warnungen aktivieren

Beide Schalter sind standardmäßig aus (nur Umgebung, im Dashboard schreibgeschützt). Reihenfolge: (1) Image mit den Migrationen 016 und 017 ausrollen (Migrationsjob, Replikate migrieren nicht selbst); (2) optional die Kreisliste einmalig laden: `tools/seed_warncells.sh | mariadb <db>` (liest `tools/data/warncells-district.txt`, Stand 07.11.2026; optional anderer Pfad als Argument; 402 Kreis-Warnzellen; ohne Seed akzeptiert der Server jede wohlgeformte ID); (3) `WARN_INGEST_ENABLED=true`: der Leader `warn` lädt alle 60 s den DWD-Feed `DISTRICT_DWD_DIFF` bzw. alle 15 min `_STAT` (ETag, nur DE/EN), `/v1/warnings/active` antwortet, Fähigkeit `warnings`; (4) zuletzt `WARN_PUSH_ENABLED=true` (braucht `PUSH_ENABLED=true`): Warn-Abos und Warn-Pushes, Fähigkeit `warnings_push`. Push erst nach Antwort des DWD auf die Rückfrage und Freigabe des Datenschutztexts. Zurück: Schalter entfernen, die Daten bleiben bis zur Bereinigung (24 h Nachlauf) liegen.

## Datenschutzseite und englische Seiten (`SITE_EN_ENABLED`)

**Deploy-Hinweis (10. November 2026).** `/datenschutz` zeigt nach dem Update direkt die neue, gekürzte deutsche Fassung (kein Schalter). Vorher prüfen: `OPERATOR_NAME`, `OPERATOR_ADDRESS`, `OPERATOR_EMAIL` gesetzt (sonst sichtbarer Hinweis auf der Seite); optional `PROXY_LOG_NOTE` mit der tatsächlichen Frist der Proxy-Protokolle (Seite sagt sonst nur „befristet“; keine Frist behaupten, die nicht gilt). Der Absatz „Amtliche Warnungen“ erscheint nur, wenn `PUSH_ENABLED=true` und `WARN_PUSH_ENABLED=true` gesetzt sind (nur Umgebung, Neustart). Die Seite beschreibt Regenhinweise und Live Activities; sie passt zu einem Betrieb mit `PUSH_ENABLED=true`.

Englische Seiten: `/en/support`, `/en/imprint`, `/en/marketing` (die deutschen Pfade bleiben unverändert; es gibt keine englische Datenschutzseite). Standard `SITE_EN_ENABLED=false` (live im Dashboard schaltbar): die drei Pfade antworten `404`, die deutschen Seiten zeigen keinen Sprachlink. An: `200` mit `Content-Language: en`; Rückweg `SITE_EN_ENABLED=false`. Der Warn-Baustein der Datenschutzseite ist nur auf Deutsch vorhanden.

## Stellschrauben

- **Replikate:** `RADAR_REPLICAS` (Standard 2). Zwei genügen für unterbrechungsfreie Rolling Updates; die Last ist klein. Änderung in der `.env`, dann `deploy/swarm/update.sh --force` oder `docker service scale radar_radar=<n>` (Letzteres überschreibt die `.env` nicht).
- **Platzierung (optional):** `PLACEMENT_CONSTRAINT_1` bis `_3` (harte Bedingungen für `radar`, z. B. `node.role==worker`; drei Plätze, da Compose keine Listen aufteilt), `PLACEMENT_SPREAD` (weiche Verteilung nach Knoten-Label, z. B. `node.labels.zone`, keine Garantie). `PINNED_NODE` + `PINNED_REPLICAS`: zweiter Dienst `radar-pinned`, garantiert mindestens einen Container auf diesem Hostnamen (Swarm kann das nicht in einem Dienst); nur aktiv, wenn beide gesetzt sind, ohne veröffentlichten Port; `swarm-deploy.sh` hält ihn bis nach der Migration auf 0. `EXCLUDE_LABEL` (z. B. `reserved`): ergänzt `node.labels.reserved!=true` bei `radar`, `migrate` und `dashboard`; ein so markierter Knoten bekommt nur auf ausdrücklichen Wunsch (`PINNED_NODE`) Container. Konvention, kein harter Schutz (hart nur per `docker node update --availability drain`). Alle Variablen leer = Verhalten unverändert. Ein Radar-Container von `radar-pinned` nimmt wie jedes Replikat an Ingest und Claim teil.
- **Ressourcenlimits:** `RADAR_CPU_LIMIT` (z. B. `1.5`) und `RADAR_MEMORY_LIMIT` (z. B. `512M`), `0` = unbegrenzt. Passende Werte sind nicht gemessen; erst beobachten, dann begrenzen.
- **Retention:** `RETENTION_RUNS` (Standard 16, Minimum 15). Bei 16 Läufen liegt der Datenbestand nach den Messungen unter etwa 25 MB.
- **Historie:** `HISTORY_HOURS` (Standard 48; nur 48 oder 72) gilt für alle Karten. Radar allein: etwa 4 bis 17 MB bei 48 h (576 Analysebilder, siehe Architektur). Mit allen Zusatzebenen wächst der Bestand deutlich, siehe „Eine Dauer für alle Karten“.
- **Cache:** `CACHE_MAX_MB` (Standard 64) je Replikat. Die aktuellen Slots belegen etwa 0,2 bis 2 MB; der LRU ist reichlich bemessen. Der Reverse Proxy braucht keinen Cache.
- **Ingest:** `FETCH_WORKERS` (Standard 3) bewusst klein halten, um den DWD zu schonen.

Änderungen an der `.env` werden erst mit einem neuen Rollout wirksam (`update.sh --force`), da `swarm-deploy.sh` den Stack erneut deployt.
