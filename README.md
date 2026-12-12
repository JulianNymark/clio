# Clio

macOS-app for opptak, transkripsjon, talerutskilling og analyse av brukerintervjuer.
Utviklet for NAV Arbeids- og velferdsdirektoratet.

**Versjon**: 1.5.0-beta.1 · **Krever**: macOS 14 Sonoma · Apple Silicon · 16 GB RAM · 30 GB ledig disk

---

## Funksjonalitet

| Steg | Funksjon | Teknologi |
|------|----------|-----------|
| 🎙️ Opptak | Innspilling direkte i appen | AVFoundation |
| 📝 Transkripsjon | Norsk og flerspråklig tale-til-tekst, lokalt | NB-Whisper Large (innebygd) eller Whisper large-v3 / turbo / full presisjon (lastes ned i appen) — whisper.cpp/GGML på Metal |
| 👥 Talerutskilling | Hvem som snakker når | RØDE dobbelkanal (eksakt), FluidAudio CoreML eller VibeVoice-ASR via MLX (valgfri, 5,3 GB modell), ordnivå |
| 🔒 Anonymisering | Fjern navn og personnummer | BERT-NER via CoreML, i appen |

Ingen Python, ffmpeg eller skytjenester er nødvendig — alle modeller kjører lokalt på Macen.

## Modeller

**Innebygd i appen** (må ligge i `Resources/` før bygg, se [docs/MODEL_SETUP.md](docs/MODEL_SETUP.md)):

| Modell | Fil | Størrelse |
|--------|-----|-----------|
| NB-Whisper Large (renset) | `ggml-nb-whisper-large-q5_0.bin` | ~1,1 GB |
| NB-Whisper Large (ordrett) | `ggml-nb-whisper-large-verbatim-q5_0.bin` | ~1,1 GB |
| Anonymisering (BERT-NER) | `NBBertNER.mlmodelc` + tokenizer | ~100 MB |

**Valgfrie, lastes ned i appen** under *Innstillinger → Transkripsjon → Modell*:

| Modell | Størrelse | Bruk |
|--------|-----------|------|
| Whisper Large v3 | 1,1 GB | Blandet norsk/engelsk |
| Whisper Large v3 Turbo | 0,6 GB | Rask, litt lavere nøyaktighet |
| Whisper Large v3 (full presisjon) | 3,1 GB | Høyest flerspråklig nøyaktighet |

Nedlastede modeller og talerutskillingsmodellene (~100 MB, første gang) lagres i
`~/Library/Application Support/Clio/` og lastes aldri opp noe sted.

## Systemkrav

| Krav | Minimum | Anbefalt |
|------|---------|----------|
| Mac | Apple Silicon (M1+) | M2 Pro / M3 |
| macOS | 14 Sonoma | 15 Sequoia |
| RAM | 16 GB | 32 GB |
| Ledig disk | 30 GB | 50 GB |

> Intel Mac støttes ikke. Transkripsjonen bruker Metal/Apple Silicon.

---

## Bygg og kjør lokalt (uten Xcode-UI)

Forutsetninger: full Xcode installert (`xcode-select -p` skal peke på Xcode), `cmake` og `git`.

MLX/VibeVoice krever Metals verktøykjede, som er en egen nedlasting i nyere Xcode:

```bash
xcodebuild -downloadComponent MetalToolchain
```

```bash
# 1. En gang per klone: bygg whisper.cpp-frameworket (gitignorert artefakt)
./scripts/build-whisper-framework.sh

# 2. En gang per klone: hent/generer modellene som ikke ligger i git
#    (NB-Whisper GGML + NBBertNER CoreML) — se docs/MODEL_SETUP.md §1c og §2

# 3. Bygg appen (Debug er standard)
./scripts/build-app.sh
#    → .build/derived/Build/Products/Debug/Clio.app

# 4. Kjør
open ".build/derived/Build/Products/Debug/Clio.app"
```

Etter kodeendringer: kjør `./scripts/build-app.sh` på nytt og åpne appen.
`CONFIG=Release ./scripts/build-app.sh` gir en optimert build.

## Installer som vanlig app

```bash
./scripts/install-local.sh
```

Bygger (Release som standard), kopierer `Clio.app` til `/Applications` (eller
`~/Applications` hvis `/Applications` ikke er skrivbart) og signerer ad-hoc.
Appen beholder samme bundle-id, så opptak, revisjonslogg og nedlastede modeller
i sandkassecontaineren beholdes ved reinstallasjon.

Dette er en **lokal** installasjon — ikke notarisert og ikke ment for
distribusjon til andre maskiner. For TestFlight/NAV-distribusjon, bruk
`./scripts/archive.sh` og prosessen i [docs/VERSIONING.md](docs/VERSIONING.md).

## Dokumentasjon

All dokumentasjon er indeksert i [docs/README.md](docs/README.md).
Arkitekturbeslutninger ligger i [docs/decisions/adr/](docs/decisions/adr/).
