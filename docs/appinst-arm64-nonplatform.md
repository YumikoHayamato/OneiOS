# appinst: far girare app di terze parti arm64 (patch 0093; era la 0083 sul ramo dell'installatore)

Owner: appinst. Patch kernel: `kernel/patches/oneios-hosted/0093-arm64-nonplatform-thirdparty.patch`.
Data: 2026-11-30. Branch: `appinst-arm64-nonplatform`.

## Il problema in una frase
Le .ipa di terze parti scaricabili sono **arm64-only** (verificato: 7/7 — Delta, Feather, LiveContainer,
SideStore, Swiftfin, UTM, Moonlight; arm64e è l'opt-in "Enhanced Security" da iOS 26, non il default).
Oggi un binario gira solo se il suo CDHash è in una trust cache, e un hit trust cache lo marca **platform**.
Un binario **arm64 + platform** viene ucciso all'exec (l'ABI platform arm64 è ritirata su questo OS). Quindi
un'app scaricata, anche se firmata e fidata, non parte.

## La soluzione (minima, un solo file sorgente)
`arm64 gira` già qui: grado 9 in `ml_grade_binary`, user-PAC spento dalle nostre patch di board
(`droidvm-native-pac-user-jop`, `0027-user-pac-off-narrow-host`). Il blocco è **solo** il flag platform.

La 0093 agisce in `bsd/kern/ubc_cs_blob_add()` (il NOSTRO XNU sorgente), **subito dopo** il controllo firma
MACF/AMFI: per un blob **arm64 (non-arm64e)** che AMFI ha appena validato e marcato platform, toglie
`CS_PLATFORM_BINARY`/`CS_PLATFORM_PATH` (e `csb_platform_binary`). Risultato: la firma resta `CS_VALID`, ma il
processo gira **non-platform** → il kill arm64-platform non scatta, sandbox e permessi sono quelli normali di
un'app di terze parti. Il controllo a valle (`load_result.platform_binary`, `task_set_platform_binary`) deriva
tutto da `csb_platform_binary`, perciò toglierlo qui è il punto di leva giusto.

- Niente bypass della firma AMFI: l'app passa AMFI perché i suoi CDHash **sono nella trust cache** (ce li mette
  l'installatore, come per 2048/Bench). `amfi-only-platform-code` non rifiuta perché il blob è fidato.
- Gated `#if XNU_HOSTED || XNU_ONEIOS_NATIVE` (il telefono è la build **native**: `build-native.sh`,
  `CONFIG_XNU_ONEIOS_NATIVE=y`, NON `XNU_HOSTED` — perciò `#if XNU_HOSTED` da solo NON basterebbe).
- Boot-arg `oneios-arm64-nonplatform` (default 1) e una riga di log per ogni demozione.
- Il sistema è tutto arm64e → non viene mai toccato.

## Scelta di design da confermare (regola-arch vs dev-list esplicita)
La 0093 usa la **regola per architettura**: *qualunque* blob arm64 (non-arm64e) in trust cache diventa
non-platform. È sicura perché nessun binario di sistema è arm64 liscio, e non richiede nuova plumbing (zero
modifiche a loader/xnuhost) → **testabile subito**. L'alternativa (una **dev-list** esplicita di CDHash in un
sidecar separato, demozione solo per quelli) è più granulare/auditabile ma richiede plumbing nuovo in
`runtime/loader` + xnuhost (Rust) non testabile ora. Proposta: regola-arch per v1, dev-list come v2 se la vuoi.

## Caveat onesto (verifica on-device pendente)
Nel sorgente xnu-12377 upstream il kill arm64-platform in `kern_exec.c` è **solo** macOS+DriverKit. Il kill
generale su iOS sta nel **kext AMFI binario** (non leggibile come sorgente). Quasi certamente dipende dallo
stato platform che la 0093 azzera, ma c'è una piccola possibilità che AMFI decida prima: **va confermato sul
telefono**. Se l'app venisse ancora uccisa, il passo successivo è un tocco mirato nel percorso AMFI (stile delle
patch owner-skip esistenti), sempre ristretto ai soli blob arm64.

## Flusso di test (quando colleghi il telefono)
Telefono NON collegato ora: questi passi sono pronti per dopo.

1. **Costruisci il kernel native con la 0093:**
   `scripts/bg.sh kernel-native env NATIVE_OUT=lead kernel/build-native.sh`
   (la 0093 è in `series`; verifica nel log che la patch applichi senza fuzz).
2. **Prepara una prima app arm64 reale** — es. Delta dalla GitHub release ufficiale (arm64). Riusa il flusso
   addon esistente (`take25/mk-addon.sh` + `apps/appsaddon.py` + `mk-trust.py`), con due accortezze:
   - **tutti** i Mach-O dell'.ipa (eseguibile + ogni `.dylib`/`.framework` interno) vanno firmati ad-hoc a
     pagine 4K con MH_PIE e i **loro** CDHash aggiunti a `owner-trust.json` — altrimenti dyld blocca i
     framework al caricamento (appinst `collect_machos` li raccoglie già ricorsivamente: riusare quella logica).
   - **non** forzare arm64e: l'app è arm64, va tenuta arm64 (lo slice e la firma).
3. **Rigenera l'image set** (`take25/images.sh` o equivalente) e avvia il guest.
4. **Verifica nel log del guest:**
   - `OneiOS: arm64 (non-arm64e) trusted blob run as non-platform (proc: N)` per l'app e i suoi framework;
   - l'app parte e compare in SpringBoard (via `oneios-appreg`), senza SIGKILL all'exec.
5. **Se viene ancora uccisa:** è il kext AMFI → applicare il tocco mirato nel percorso AMFI (vedi caveat).

## Verso l'obiettivo pieno (senza PC, dal telefono)
Questa patch è l'abilitatore. L'installatore vero e proprio (sul telefono: la PR #1 appinst rifatta attorno al
modello non-platform, oppure sul PC: `install-ipa.py`) riusa `macho.c`/`unzip.c` della PR #1, firma ad-hoc
**tutti** i Mach-O, aggiunge i CDHash alla trust cache e registra con `oneios-appreg`. La pagina `serve.m` della
PR #1 **non** va riusata così com'è (listener root non autenticato). Dettagli in BACKLOG.md.
