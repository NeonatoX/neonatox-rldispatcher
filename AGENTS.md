# neonatox-RLDispatcher

Fake ELF dynamic linker (`ld-linux-x86-64.so.2`) for Linux x86-64. Part of the neonatox ecosystem.

## Build

Primary build is **meson** (installs binaries to the *host*, config, profile, interp
symlink, and the E2E test). The manual `gcc` recipe produces identical binaries and is
kept as fallback. Compilation can be done as a normal user in the project directory
(`meson test` needs no root). The human compiles and does the root install (not the agent).

```bash
meson setup build --prefix=/usr        # options: -Dglibc_sysroot=... -Dneonatox_dir=...
meson compile -C build
meson test -C build                    # E2E, no root needed
sudo meson install -C build            # binaries + conf + profile + interp symlink + ldconfig
```

Manual recipe (same as meson outputs; defaults `NEO_SYSROOT=/usr/lib/glibc6`,
`NEO_BINDIR=/usr/lib/neonatox`):

```bash
# 1. Proxy shared library (no libc: leaves symbols undefined, resolved by glibc
#    at runtime. Linking with musl `gcc -ldl` would emit NEEDED [libc.so] (musl
#    soname) -> "invalid ELF header" in the glibc loader. Must use -nostdlib.
#    Meson passes -DNEO_SYSROOT/-DNEO_BINDIR + b_lundef=false.
#    -ftls-model=initial-exec: the strict-scan state is per-thread TLS and the
#    proxy is ALWAYS LD_PRELOAD'd (never dlopen), so initial-exec applies.
gcc -nostdlib -shared -fPIC -ftls-model=initial-exec -o libnrld-proxy.so \
    -I/usr/lib/glibc6/usr/include \
    proxy_readlink.c

# 2. Fake loader binary (freestanding, no libc) -- un TU por modulo
gcc -nostdlib -static -ffreestanding -fno-stack-protector -O2 -s \
    -o nrld \
    nrld.c utils.c elf_parser.c sysroot_manager.c appimages.c executor.c
```

## Architecture

`nrld` está dividido en módulos (uno por .c, compilados juntos por meson). Las
dependencias van en **una sola dirección**, sin ciclos:

```
utils  <-  elf_parser  <-  sysroot_manager  <-  appimages  <-  executor  <-  nrld (entry)
```

| Módulo | Rol |
|---|---|
| `nrld.c` | Solo el stub de entrada `_start` (asm) que pasa el stack a `nrld_main()`. |
| `utils.c/.h` | Runtime freestanding: syscalls crudos `syscall0..4`, strings, log por niveles a stderr, helpers de fichero/ruta, `rm_rf`. |
| `elf_parser.c/.h` | Solo formato ELF: `is_elf`, `read_eident`, `get_needed_names`, `maybe_patch_abi_version`, `make_interp_patched_copy` (+ sweep de copias). |
| `sysroot_manager.c/.h` | Política musl<->glibc: `resolve_lib_path`, extralibfinder (`find_lib_under`/`find_lib_in_sysroot`), `create_shadow_copy`, guard transitivo (`scan_missing_libs`/`check_needed_libs`), `/etc/nrld.conf` (`sysroot_load_conf`), dirs extra de libs (array `g_extra_libdirs`, tope `MAX_EXTRA_DIRS`=64). |
| `appimages.c/.h` | AppImage type-2: extracción squashfs, binario interno, walkers de libs internas y plugin Qt. |
| `executor.c/.h` | Flujo principal: env/auxv, modo root vs usuario, watchdog, `launcher_bin_redirect`, `cleanup_run_residue`, `--help`. |
| `nrld_paths.h` | Constantes de compilación compartidas (`NEO_SYSROOT`, `NEO_BINDIR`, loader real, dirs del sysroot, `GCONV_DIR`, proxy). |

El estado compartido se expone con **funciones de acceso** (no con globales
abiertos): cada módulo es dueño de sus datos.

Dos componentes working together:

- **nrld** (`nrld.c` + módulos) → Fake dynamic linker instalado en el host en `/usr/lib/neonatox/nrld` (symlink `/lib64/ld-linux-x86-64.so.2` → nrld). El kernel carga nrld en lugar del loader glibc real. Determina el binario real, arma `LD_LIBRARY_PATH`/`LD_PRELOAD`, luego:
  - **Root mode**: forks and swaps symlinks to run under the real linker, then restores symlinks
  - **User mode**: creates a **patched copy of the app in its own directory** (`<appdir>/<base>.nrld-<pid>`, `make_interp_patched_copy()` in `elf_parser.c`) whose `PT_INTERP` is rewritten to the real loader (the string is embedded at the copy's EOF, so there's no length limit), then `execve`s that copy. The kernel loads the real `ld-linux` **in-process** as a normal interpreter, so `/proc/self/exe` stays the app copy (same dir → resources/omni.ja/icudtl.dat still resolve) and `LD_LIBRARY_PATH`/`LD_PRELOAD` are inherited from the env. No more `--library-path` flag needed; identical search precedence (env == flag).
  - **Fallback**: if the copy can't be created (app dir not writable) or the ELF has no `PT_INTERP` (static/musl binary), nrld falls back to the old `execve(REAL_LOADER, [--library-path, ...])`.

- **`proxy_readlink.c`** → `LD_PRELOAD` library that intercepts `readlink("/proc/self/exe")` to return the real binary path instead of the fake loader path — **only in loader-as-main mode** (detected via a raw `readlink` of `/proc/self/exe` whose basename is `ld-*`; in user mode the kernel already answers with the app copy and the rewrite is skipped, else Chromium/Electron SIGTRAP). Also enforces the strict sysroot dlopen allowlist (see below), and **scrubs `LD_LIBRARY_PATH`/`LD_PRELOAD` from the envp passed to musl targets** through interposed `execve*`/`posix_spawn*` (see "LD_* scrub on exec" below). Freestanding (built with `-nostdlib`): no `NEEDED`, libc symbols resolved by glibc at runtime.

## Key constraints

- **x86-64 only** — uses raw `syscall` instructions and x86-64 register conventions
- **No libc in nrld** — all functions reimplemented via raw syscalls (no malloc, no printf, etc.)
- **Hardcoded paths** — `REAL_LOADER`, `INTERP_PATH`, `SYSROOT_LIBS` etc. are compile-time constants in `nrld_paths.h` (`NEO_SYSROOT`/`NEO_BINDIR`)
- **Installation requires root** — binaries y config van al host (`/usr/lib/neonatox/`, `/etc/nrld.conf`, `/etc/profile.d/nrld-profile.sh`) y se crea el symlink `/lib64/ld-linux-x86-64.so.2`; el sysroot glibc queda en `/usr/lib/glibc6/`
- Code comments and README are in Spanish

## Known behavior

**Logging (fix de Investigacion_05):** nrld writes its diagnostics to **stderr only**, never
stdout, and is **silent by default** (level 0, only hard `[ERROR]`). The old behavior spammed
stdout with `[DEBUG]`/`[ADV]` lines, which broke make `$(shell ...)`, `lto-wrapper`/`collect2`
and glibc pipe protocols (nrld lines tokenized into `ld` args). Levels:
`0=off(only [ERROR])`, `1=+[ADV]`, `2=+[INFO]/[OK]`, `3=+[DEBUG]`. Gating is per-line by the
prefix, buffered in `print_msg` (freestanding, line-buffered to fd 2); `print_out` is stdout
for `--help` only; `print_err` is fd 2 always. Set per-process with `NRLD_DEBUG=<0-3>` (env),
globally with `log_level = <0-3>` in `/etc/nrld.conf`, or with `--verbose`/`--quiet` when nrld
is invoked directly. The conf parser (`sysroot_load_conf`) works **per line** (`key = value`
or `key=value`); the old space tokenizer never saw the `=` in the documented `key = value`
form, so `log_level`, `library_path` and `proxy` were silently ignored and only the bare
`strict` token took effect. `NRLCONF_PATH` is `#ifndef` so meson builds a `nrld-conf`
variant pointing at a build-dir conf for the E2E. In user mode the interp-patched copy
already prevents nrld re-entry on
children re-exec (real loader interp), so the report's make/lto-wrapper failure no longer
occurs even in the loader-as-main fallback — diagnostics just don't pollute the parent's
captured stdout.

`nrld` must NOT try to load non-ELF files, or it recursively intercepts processes that exec non-binaries (e.g. Firefox launching a crash handler over a `.dmp` file, which segfaults with "invalid ELF header"). Early-exit guard: `is_elf()` check after `file_exists()` (`elf_parser.c`) — non-ELF files cause an immediate clean `exit(0)`.

**AppImage / type-2 ELFs (`EI_ABIVERSION`):** AppImage-style ELFs carry a non-zero `EI_ABIVERSION` (byte 8 of `e_ident`, e.g. `0x41`/"AI"), which the glibc loader **rejects outright** with "ELF file ABI version invalid" — before any NEEDED/lib logic. `maybe_patch_abi_version()` (in `elf_parser.c`) detects a non-zero byte 8 after the `is_elf` check and creates a **patched copy** in `/tmp/nrld-<pid>/` with that byte zeroed, then execs the copy instead of the original. Original path is untouched and kept for `NEONATOX_REAL_EXE` (dlopen allowlist). Verified: ABI-65 ELF → patched copy `ABIVERSION=0` exec'd; normal ELFs are run as-is (no patch).

**Children that re-exec their own binary (Firefox/Chromium tabs, `process exited with status 1`):** Firefox + Brave content processes are spawned by re-exec'ing their own executable. They resolve it through `/proc/self/exe` by mechanisms that **bypass LD_PRELOAD** (`open`+`read` of the magic symlink, or a raw `readlink` syscall), so the proxy's interposed libc `readlink` never fires. Under the old user mode (`execve(REAL_LOADER, [--library-path, ...])`) the kernel's `/proc/self/exe` was the loader, so children re-exec'd the loader **as the program**: glibc treats the first non-option argv as the app, fails, and exits 1 (the observed "process N exited with status 1" storm; those PIDs never show a `[DEBUG] NeonatoX` line). Fixed by **user-mode** executing a patched copy (`make_interp_patched_copy`) whose `PT_INTERP` is the real loader: the kernel loads it **in-process**, `/proc/self/exe` is the copy inside the app dir, and children re-exec it successfully through ANY mechanism — no nrld, no loader-as-main, no interposition required. Children that run this way are glibc-natural: inherited `LD_LIBRARY_PATH`/`LD_PRELOAD` configures the in-process loader identically. **Residue cleanup (watchdog):** before exec'ing the copy nrld forks a tiny **watchdog** that polls `kill(getppid(), 0)` + `/proc/<parent>/stat` (30 ms) until the app (the process nrld became via execve) dies, then unlinks the copy `<base>-nrld-<pid>`, the ABI-patch dir `/tmp/nrld-<pid>`, the AppImage extraction and the DT_NEEDED-absolute patches — so nothing is left after a normal exit (verified: `need_vdpau` leaves 0 copies over repeated runs). The sweep in `make_interp_patched_copy()` stays as a backstop for the marginal cases (app SIGKILL'd/Ctrl-C'd: both processes in the group die before the watchdog cleans; a child that outlives the main and re-execs the copy after it's gone). Removing the copy *early* (while the app lives) is still forbidden — children re-exec that path while the tree runs.

**IMPORTANT — the copy name and IPvproxy readlink gate (Chromium/Electron SIGTRAP root cause, verified live):** the gating fact is that the crash of Brave/Heroic/Electron under nrld was **NOT the copy name** — it was the proxy's `readlink("/proc/self/exe")` interposition. In user mode the kernel's `/proc/self/exe` already points at the copy inside the app dir (correct); the proxy rewrote the answer to `NEONATOX_REAL_EXE` (the *original* binary path), so any Chromium-family recursive self-exe resolution saw a path that differs from the running binary (whose interp would re-enter nrld) and died `NOTREACHED`/SIGTRAP in early startup. Isolated empirically with the same clean-named Electron copy: traps with `NEONATOX_REAL_EXE` in env (K/L), lives without it (J/H). Fix (`proxy_readlink.c`): `init_proxy` runs a raw `readlink` of `/proc/self/exe`; only when the basename is `ld-*` (loader-as-main fallback, no patched copy) does the override to `NEONATOX_REAL_EXE` apply — user mode always returns the kernel answer. The copy is still named `<base>-nrld-<pid>` (dashes, no leading dot) so residues are visible and Chromium never sees a dot-prefixed basename, but that is cosmetic, not the fix.

**LD_* scrub on exec (glibc app → musl child, OpenCode/GTK crash root cause, fixed):** a glibc app under nrld runs with `LD_LIBRARY_PATH=<sysroot dirs>` + `LD_PRELOAD=libnrld-proxy.so` in its env (required by its in-process loader). When it spawns a **musl** binary (`bwrap` from glycin sandboxes, a shell, `git`, ...) handing over that envp unchanged, the musl loader searches `libcap.so.2`/`libreadline`/... in the glibc dirs → `Error relocating ... __isoc23_strtoul: symbol not found` → exit 127 → the app dies on a GTK assertion (`Gtk:ERROR ... ensure_surface_for_gicon`, seen on `ai.opencode.desktop`) — same mechanism as the broken `git`. Fix in `proxy_readlink.c`: interpose `execve`/`execv`/`execvp`/`execvpe`/`fexecve`/`posix_spawn`/`posix_spawnp`; if the **target is musl** (ELF with `ld-musl-*` PT_INTERP — inspected via `open`+`pread`, PATH-resolved when argv[0] has no `/` — or a `#!` whose interpreter is musl, one level), copy the envp **without** `LD_LIBRARY_PATH`/`LD_PRELOAD` (those two only). Safe both ways: glibc children re-enter nrld via PT_INTERP, which re-injects `LD_*` from its config, so they lose nothing effective; musl children get a clean env. **GAP (documented, not interposed):** `execl*` (libc builds the envp internally and routes through the wrapper) and `execveat` — an app spawning musl via `execl*` would still leak the env; in practice GLib/Rust apps use `execve`/`posix_spawn`. Verified live: without proxy (or with the old Oct-10 installed one) `bwrap` dies with `libcap.so.2: __isoc23_strtoul`; with the fresh build proxy it runs normally. E2E: `test/run_tests.sh` cases 6/7 use ELF probes from `test/gen_probes.py` that call `execve` **through a handcrafted PLT** (a raw `syscall` 59 would bypass the interposition entirely) — case 6 expects exact output `L= P= FOO=bar` (musl child clean, own var kept), case 7 expects `FOO=bar` (glibc child keeps full env). The probes link `libc.so.6` because the preloaded proxy references `environ` (data symbol, resolved at load time). Tests point nrld at the build's proxy via **`NEONATOX_PROXY=<path>`** (env override nrld imports for its `LD_PRELOAD`: env > conf > `NEO_BINDIR` default), so the E2E exercises the fresh binary without `sudo meson install`.

**Why user mode needs the app dir writable:** the interp-patched copy is created next to the app so `dirname(/proc/self/exe)` still resolves `omni.ja`/`icudtl.dat`/resources. In read-only dirs nrld falls back to the old loader-as-main scheme (children of such apps re-break, but the app itself runs).

Verified end-to-end in this env: `needvdpau2` (PT_INTERP + NEEDED `libvdpau_trace.so.1` in a sysroot subdir) → patched copy with `PT_INTERP=/usr/lib/glibc6/usr/lib/ld-linux-x86-64.so.2`, kernel exec → in-process real loader → NEEDED resolved via env → rc=0. Static/no-interp ELFs cleanly fall back (`[ADV] Binario sin PT_INTERP ...`).

**Live result after the readlink gate (root install of new nrld + proxy):** Brave, balenaEtcher (Electron) and modern Firefox (vanilla) all run under nrld — the Chromium/Electron SIGTRAP family is gone. The gate fix (user mode keeps the kernel's `/proc/self/exe` answer) resolved every Electron app; the `-nrld-<pid>` copy naming is cosmetic. Heroic and other type-2 AppImages go through the same user-mode flow (nrld extracts to `/tmp/nrld-appimage-<pid>/`, writable, then a `heroic-nrld-<pid>` copy) so they inherit the same fix.

**Internal-binary discovery (AppRun is the canonical entry):** the AppImage runtime only ever execs `AppRun`, so nrld honors it as-is — BUT only for the two forms that are safe: a **symlink→ELF** (OCAT) and a **`#!` script** (Heroic, balena). A plain-ELF `AppRun` is deliberately NOT preferred: those launchers (OpenShot) break when run naked instead of the real app binary (their bundled libncurses TUI + `.desktop` check). Script case: nrld `execve`s `AppRun` **directly** (no loader/copy, no `LD_PRELOAD` — feeding the glibc proxy to the musl bash would contaminate it) with the inherited env plus `APPDIR=<extraction root>` and `APPIMAGE=<AppImage path>` (what the real runtime sets; without `APPDIR` script-resolved-AAppDir breaks for any arg `$1`). The script then execs the real internal ELF (`heroic`, `balena-etcher.bin`, ...) which re-enters nrld as the interp of a plain binary in that dir → standard user mode (patched copy → in-process glibc loader). **Before this, `find_internal_bin` fell back to "the first top-level ELF executable" and picked `libvulkan.so.1` over `heroic` (a `.so`, marked exec) → nrld ran the glibc loader with a shared object as the program → SIGSEGV ("intenta ejecutar una lib en tmp").** The generic ELF scan now also skips `.so` files. Verified: Heroic 2.22.1 AppImage launches and runs (frontend ready, wine downloads, legendary/gogdl/nile/comet all run through nrld user mode); OCAT (symlink→`OCAuxiliaryTools`) and CARTRIDGE (script→`cartridge`) pick the right binary; OpenShot picks `usr/bin/openshot-qt` (AppRun plain-ELF launcher correctly bypassed) and reaches the full Qt GUI.

**Extraction dir hygiene:** each AppImage launch leaves ~600 MB in `/tmp/nrld-appimage-<pid>/` (extraction + `heroic-nrld-<pid>` copy), so `extract_appimage` first runs `sweep_stale_appimage_dirs`: any `/tmp/nrld-appimage-*` dir that no live process references (no `/proc/<pid>/exe` inside it, no `/proc/<pid>/cwd` == it) is recursively removed. A running instance keeps its own dir (its exe/cwd live there); stale dirs from exited runs are cleaned on the next launch. With the watchdog, the extraction dir of a run is also removed at app exit (`cleanup_run_residue`), so fresh runs usually don't even hit the sweep.

**Mozilla-launcher binaries (`firefox`/`firefox-bin`, Firefox moderno + ESR regression, fixed):** the `firefox` shipped in official tarballs (also `firefox-esr`, Living the same in `/home/neonatox/Descargas/`) is NOT a script — it's a tiny ELF (only `libc`/`libpthread` NEEDED) whose `main` resolves the real binary via `readlink("/proc/self/exe")` and appends `-bin` (strings: `/proc/self/exe`, `-bin`, `Couldn't find the application directory.`, `Exec failed with error: %s`). In user mode `/proc/self/exe` is the patched copy `<dir>/firefox-nrld-<pid>`, so the derived target is `<dir>/firefox-nrld-<pid>-bin` → **`Exec failed with error: No such file or directory`** (reproduced; also affected ESR). Feed `firefox-bin` directly (patched copy) → browser starts (fontconfig init + full process tree, previously "Firefox moderno runs" only because we had launched `firefox-bin` directly). Fix: `launcher_bin_redirect()` in `executor.c` — in user mode, if the target basename is `X` and a sibling `X-bin` exists in the same dir and is an ELF, nrld redirects to `X-bin` (same argv, skips the launcher). Root mode is untouched (the launcher runs natively there and its `/proc/self/exe` is the app path). Verified live: both Descargas Firefox build and ESR reach a running browser (Socket/RDD/GPU + main processes); Tor Browser unaffected (`firefox.real` is the app, not a launcher pair). Wine diagnostic (context): Proton-CachyOS wine 11 runs under nrld user mode up to its own preloader which needs `/lib/ld-linux.so.2` (32-bit) for ANY PE — host musl has no multilib, so wine needs a 32-bit glibc in the sysroot or a wow64 runner.

## musl ↔ glibc ABI isolation (CRITICAL)

The host is **musl-based** (`/lib/ld-musl-x86-64.so.1`), `/usr/lib/glibc6/` is the isolated glibc sysroot, and the goal is transparently running glibc binaries over musl without contaminating the musl env.

- **A glibc GUI app (e.g. Firefox) dlopens the GTK/GNOME stack at runtime** (`libgtk-3.so.0`, `libpango-1.0.so.0`, `libcairo.so.2`, `libglib-2.0.so.0`, X11, dbus, ...) from `/usr/lib/`, which are **musl-built** there. Musl libs depend on `libc.so` (musl soname); the glibc loader provides `libc.so.6`. Loading musl libs under the glibc loader = **two libcs in one process** → glibc `strtod_l()` dereferences a musl-AbI `locale_t` (observed `%rcx=0`/SIGSEGV at `__GI_____strtod_l_internal+0x1a`), crashing the glibc app.
- **Root cause of Firefox crash (coredump confirmed):** the sysroot currently ships only core glibc; it is **MISSING the whole GNOME/GUI stack** (gtk, pango, cairo, gdk-pixbuf, atk, atk-bridge, harfbuzz, glib2, gobject, gio, fribidi, X11, dbus, asound — all absent from `/usr/lib/glibc6/usr/lib`, present only as musl in `/usr/lib`).
- **Fix strategy:** place **glibc** builds of the entire GNOME stack in `/usr/lib/glibc6/usr/lib`. Verified precedence: glibc's loader searches `--library-path`/`LD_LIBRARY_PATH` **before** its compiled-in system path `/usr/lib`, so sysroot copies always win over musl ones.
- **NOTE:** `--inhibit-rpath`/`--inhibit-cache` do **NOT** block the loader from falling back to its compiled-in `/usr/lib` when a lib is absent in the sysroot; a missing sysroot lib silently resolves to musl `/usr/lib`. Keeping musl out therefore requires a complete sysroot GUI stack, not loader flags.

### Sysroot sanity check (must be a glibc userland, `sysroot_glibc_sanity`)

`nrld` aborts before extracting an AppImage or creating any patched copy if the sysroot core is not glibc: `sysroot_glibc_sanity()` (in `sysroot_manager.c`, called from `executor.c` right after the conf/env is read) requires `NEO_SYSROOT/usr/lib/libc.so.6` and `REAL_LOADER` (`NEO_SYSROOT/usr/lib/ld-linux-x86-64.so.2`) to exist and be ELF. Without them **no** execution path can work (the interp-patched copy and the loader-as-main fallback both end in ENOENT), so this is a hard error even with `log_level = 0`, and `nrld` exits 1 without any `execve`.

The message is deliberately explicit and names the likely cause, including the musl signature (`ld-musl-x86_64.so.1`, or an ELF `libc.so` — glibc-dev's `libc.so` is a text linker script, so it does not false-positive):

```
[ERROR] El sysroot no es glibc (o esta incompleto): /usr/lib/glibc6
[ERROR] Parece un userland musl o una instalacion a medias; sin glibc
[ERROR] las aplicaciones glibc no pueden arrancar.
[ERROR]   falta el loader glibc: /usr/lib/glibc6/usr/lib/ld-linux-x86-64.so.2
[ERROR]   falta libc glibc:      /usr/lib/glibc6/usr/lib/libc.so.6
[ERROR]   encontrado loader musl: /usr/lib/glibc6/usr/lib/ld-musl-x86_64.so.1
[ERROR] Repuebla el sysroot con builds glibc (revisa el repo de nhopkg
[ERROR] y el bind-mount) y vuelve a intentarlo.
```

This was the real failure of `ai.opencode.desktop`: the sysroot had been bootstrapped from the host's **musl** nhopkg repo, so `libc.so.6`/`ld-linux-x86-64.so.2` were absent; the guard then printed `[OK]` (see next paragraph) and the run ended with two cryptic ENOENT lines (`execve de la copia falló` / `execve falló con código 2`). Repopulate by **replacing** the tree with glibc builds, never merging: the sonames collide (`libc.so`, `libm.so`, ...) and mixing both ABIs reproduces the two-libc crash.

### Pre-flight NEEDED coverage guard (in `sysroot_manager.c`)

`nrld` parses the target ELF's `DT_NEEDED` sonames (via `PT_DYNAMIC`/`PT_LOAD` vaddr→offset mapping) and — since the guard is now **transitive** — also the `DT_NEEDED` of every library that resolves inside the sysroot (see "Transitive NEEDED guard" below), checking each is resolvable in `bin_dir` + the sysroot dirs. **Strings are read per offset** with `read_at` (≤256 B), not cached in a fixed `.dynstr` buffer: the old `str_buf[262144]` truncated the table, and in large binaries (Electron: `.dynstr` ≈858 KB, every NEEDED offset > 0x40000) **zero** names were parsed, so the guard reported a false `[OK] Todas las NEEDED`. If a NEEDED lib is missing from the sysroot (so glibc would fall back to musl `/usr/lib` and mix ABIs):
- **Default:** prints an `[ADV]` warning naming the lib, but still runs (non-GUI binary baseline unaffected).
- **Strict mode** (env `NEONATOX_STRICT_SYSROOT=1` **or** the host config `NRLCONF_PATH`, default `/etc/nrld.conf`, containing `strict`): fails cleanly (exit 1) with a readable error before ever reaching the musl mixing — this is the intended "fail like a glibc system missing those libs" behavior. The config file lets plain `./firefox` be strict without an env prefix (nrld reads it via raw syscalls).

**ABI check of each resolved library:** existence alone is not enough — a "resolved" lib inside the sysroot can be a **musl** build (bootstrap from the musl repo left `libc.so`-based objects there). `lib_links_musl_libc()` reads its `DT_NEEDED`: if it declares `libc.so` (the musl soname; glibc builds depend on `libc.so.6`) the library is counted as missing and reported (`[ADV] Libreria musl dentro del sysroot glibc: <soname> (<path>)`), so strict mode fails cleanly instead of loading a second libc.

**General-purpose intent:** Firefox is only the pilot app. The goal is running **any standalone glibc binary over musl** cleanly (Brave, AppImages, OpenShot, etc.). The sysroot currently ships only core glibc + libstdc++/libgcc_s; it is **missing even base third-party libs** (zlib, bz2, lzma, zstd, libffi, expat, openssl) and the entire GUI stack. So, in strict mode, any such app fails cleanly with a generic message ("Instala las librerias glibc faltantes (no builds musl) en <NEO_SYSROOT>/usr/lib") instead of a confusing SIGSEGV. To make apps actually RUN, populate the sysroot with glibc builds of the missing libs (base + per-app queue); sysroot wins over `/usr/lib` by library-path precedence.

Verified: `locale` (all NEEDED in sysroot) clean; `needpango` (NEEDED `libpango-1.0.so.0`, musl-only) warns by default and clean-fails under strict mode.

### dlopen/dlclose interposition (in `proxy_readlink.c`)

Firefox's GTK/ICU/Pango come via **runtime `dlopen`** of `libxul.so`, not static NEEDED — so the nrld NEEDED guard can't see them. The proxy interposes `dlopen`/`dlmopen`: only active with strict mode (`NEONATOX_STRICT_SYSROOT=1`). After each real `dlopen` it scans the **whole runtime link map** (`dl_iterate_phdr`), because the object itself may be allowed (e.g. `libxul.so` in the app dir) while its **transitive NEEDED closure** pulls musl `/usr/lib` builds (`libgtk-3`, `libicuuc`, ...). If ANY loaded object resolves outside the sysroot, the handle is `dlclose`d, NULL returned, and a clear stderr message names the offending library (`[neonatox] Falta la libreria glibc para ejecutar la app: ...`) → the app fails cleanly instead of mixing two libcs and SIGSEGVing. Allowed paths: `/usr/lib/glibc6/*`, the app's own dir (from `NEONATOX_REAL_EXE`), and the running glibc loader itself (`/ld-linux-x86-64.so.2` basename — with the interp-patched user mode the rtld shows up in the link map as a normal object named its interp path, e.g. `/lib64/ld-linux-x86-64.so.2`, instead of as the always-allowed empty-name main program; it can only ever be the sysroot's glibc build); the main program (empty `dlpi_name`) is always allowed.
- Verified in this env: proxy loads cleanly under glibc with strict both off and on; sysroot-resolved loads (locale, NSS via `getent passwd`, gconv via `iconv`) are allowed and not false-rejected. Algorithm validated with a musl probe: `dl_iterate_phdr` after `dlopen(musl-lib)` correctly reveals the pulled musl deps.
- **Build caveat:** the musl host toolchain CANNOT build working glibc dynamic test binaries (`libc.a` missing `_init`/`_fini`; `dlopen` test binaries SIGSEGV at `_start`), so no live end-to-end rejection of the real `libxul→musl-GTK` chain is possible here — only the sysroot-allowed path is verified live.
- **Live result with Firefox (strict on):** holds no longer as "clean" — with the sysroot missing the whole GUI/ICU stack and the guard not yet catching `libxul`'s dlopen'd subtree, Firefox still mixed musl/glibc and SIGSEGV'd (coredump shows both libcs + musl GTK/ICU in one process). The proxy link-map scan above is the intended fix; needs root install + live re-test.

### Strict-scan state is per-thread (data race fix, `proxy_readlink.c`)

The link-map scan keeps state across the scan: `found_bad` (verdict flag), `bad_path` (offending library path) and the `verdict_cache` (memoized "allowed" paths). That state was **global** and is mutated from **concurrent `dlopen`** (Chromium opens libraries in parallel from several threads), so:
- **Data race** (reported by TSan).
- **Real bug, not just theoretical:** the `found_bad = 0` that starts every scan belongs to one thread and can wipe the verdict another thread just produced → a strict rejection is **lost silently** → the app keeps the musl build loaded (ABI mix → SIGSEGV). `bad_path` could also be copied half-way (corrupted error message).

**Fix:** the state lives in `struct scan_state` and is `__thread` (`static SCAN_TLS struct scan_state g_scan`). Per-thread verdict is identical (the link map only grows and the allowlist never changes) — verified live. `-DNRLD_SCAN_TLS=0` recompiles the state as plain globals: **only the TSan test uses it**, to reproduce the pre-fix race.
- **Footprint:** the TLS block is `VERDICT_CACHE_MAX` (2048 → **512**) × `VERDICT_PATH_MAX` (320) + 4 KB = **164 KB per thread** of static TLS (`PT_TLS` 0x2900c). The cache does **not** avoid the link-map walk (`dl_iterate_phdr` runs on every scan); it only skips the `is_allowed_path` comparisons of already-verified objects. `-DNRLD_VERDICT_CACHE_MAX=0` drops the cache → 4 KB/thread, same verdict.
- **Build:** the proxy is compiled with `-ftls-model=initial-exec` (direct TLS access, no `__tls_get_addr`). The proxy must stay **LD_PRELOAD-only**: `dlopen`ing a `.so` with initial-exec and a 164 KB TLS block exceeds glibc's static TLS surplus (512 B) → "cannot allocate memory in static TLS block". **nrld itself needs no glibc to build** (freestanding). The proxy only needs one glibc-only type (`Lmid_t`), shimmed behind `#ifndef __GLIBC__` (`typedef long int Lmid_t`); the other structs it touches (ucontext/gregs, sigaction, dl_phdr_info) have the same x86-64 layout in both libcs and the runtime ABI is always glibc, so `meson setup` prefers `<glibc_sysroot>/usr/include` when present and otherwise **warns and builds with the host headers** (identical symbol interface, verified). `-Dglibc_include=<otro-arbol>/usr/include` selects another glibc tree's headers without changing the runtime `NEO_SYSROOT`.
- **E2E (`test/tsan/`, meson test `tsan`):** 8 threads × 500 `dlopen("libm.so.6")` with `NEONATOX_STRICT_SYSROOT=1`. The script builds the proxy twice from the same source (globals vs TLS) with the **sysroot's glibc toolchain** (`/usr/lib/glibc6/usr/bin/gcc` 15.2.0 + `libtsan.so` — the musl host toolchain cannot build glibc+TSan binaries) and asserts: globals build → race reported; TLS build → no race and the harness completes; single-thread verdict unchanged (allowed inside the sysroot, rejected outside, same message).
  - **`symbolize=0` is mandatory there**: TSan's symbolizer `fork`s and deadlocks against the loader lock under concurrent `dlopen` (verified: run hangs). The script symbolizes the reported offsets offline with `addr2line`.
  - `test/tsan/tsan.supp` suppresses glibc's own noise (`_dl_find_object_update`, loader link-map updates from several threads).

### Transitive NEEDED guard (nrld)

The pre-flight guard was widened from the top binary's direct `DT_NEEDED` to a **transitive closure** (`scan_missing_libs` in `sysroot_manager.c`): it walks the dependency tree, and for every library that resolves inside the sysroot it also inspects that library's own `DT_NEEDED`, so a musl-only dependency hidden one level down is reported. Covers apps whose whole dep tree is statically linked (most standalone binaries / AppImages). It does NOT cover `dlopen`'d trees (Firefox's `libxul`) — that's the proxy link-map scan's job. Cycle/dedup via a visited soname set (depth-bounded at 512).

### Internal limit of extra lib dirs (`MAX_EXTRA_DIRS`, fix of the silent drop)

**Bug (fixed):** the extralibfinder resolves a soname that only lives in a non-standard sysroot subdir (`vdpau/`, `gvfs/`, `cairo/`, ...) and must register that dir in `g_extra_libdirs` so the runtime loader sees it (`LD_LIBRARY_PATH` / `--library-path`). `sysroot_add_extra_libdir()` used to **silently drop** the dir when the array was full and `resolve_lib_path()` still returned 1 → the guard printed `[OK] Todas las NEEDED...` while the loader in runtime failed with `cannot open shared object file` (the exact "guard says OK but the lib is invisible" class of bug this repo keeps hitting).

**Fix (`sysroot_manager.c`):**
- `resolve_lib_path()`: if the dir **cannot** be registered (`g_extra_libdirs_n >= MAX_EXTRA_DIRS`), it does **not** return the path — it emits a hard error (`[ERROR] g_extra_libdirs lleno (limite interno MAX_EXTRA_DIRS=N): no se puede registrar <dir> (libreria <soname>; se reportara como faltante)`, once per run via `sysroot_extra_libdirs_full_warn()`) and returns 0 → the guard reports the lib as **missing** (`[ADV] Falta la libreria glibc: <soname> (limite interno de dirs extra alcanzado: su dir no se pudo registrar)`) → in strict mode the run fails cleanly with "Sysroot glibc incompleto" (rc=1) instead of lying with `[OK]`.
- `MAX_EXTRA_DIRS` raised 16 → **64** and made overridable at compile time (`#ifndef MAX_EXTRA_DIRS` in `sysroot_manager.h`) so the E2E can build a `-DMAX_EXTRA_DIRS=2` variant.
- Same warning in the AppImage internal-libs scan (`appimages.c`): a dir that would not be registered stops the scan **with the error**, not silently.
- Hardening: `sysroot_add_extra_libdir()` and `append_lib_subdirs()` are now **bounded** (path copy ≤4096 B; the `LD_LIBRARY_PATH` buffers are 64 KB, `MAX_ARG_STRLEN`=128 KB). If a buffer would overflow, nrld stops appending and prints `[ERROR] buffer de rutas de librerias lleno...` — a truncated `LD_LIBRARY_PATH` is the same class of bug (a dir the loader will not see), so it must never be silent.

**E2E (permanent regression case):** `test/run_tests.sh` case 8 uses the probe `need_multi` (`test/gen_probes.py`, `build_multi()`): 4 `DT_NEEDED` — `libc.so.6` + `libvdpau_trace.so.1` (`vdpau/`), `libgvfscommon.so` (`gvfs/`), `libcairo-fdr.so` (`cairo/`) → **3 distinct extra dirs**. With `nrld-lim2` (limit 2) the third does not fit → the case asserts the hard error + the missing-lib report + **no** `[OK] Todas las NEEDED` + rc≠0 in strict mode; with the real limit (64) the same probe must run rc=0. `meson` builds `nrld-lim2` as a second target (`install: false`) and passes it to the E2E as the optional 4th argument (the case is SKIPped if absent).

### Regression cases for the sysroot/conf fixes (cases 9–11)

- **Case 9 (`nrld-conf`, `-DNRLCONF_PATH=<build>/test-nrld.conf`):** writes `log_level = 3` → expects `[DEBUG]`; `log_level = 0` → no diagnostic; `strict` + `log_level = 2` → expects `[INFO] Modo estricto activado`. This locks the line-based conf parser (the old tokenizer failed every one of these).
- **Case 10 (`need_far`):** a probe whose only `DT_NEEDED` sits at `.dynstr` offset `0x40101` (> 256 KB) and names a lib that does not exist. Asserts the name is parsed, reported as missing, **no** `[OK] Todas las NEEDED`, and rc≠0 under strict. This locks the per-offset string read.
- **Case 11 (`nrld-nosys`, `-DNEO_SYSROOT=<build>/fake-sysroot`):** creates an empty fake sysroot with an `ld-musl-x86_64.so.1` marker. Asserts the `El sysroot no es glibc` message, that the missing glibc loader is named, that the musl signature is detected, that **no** `execve` is attempted, and rc≠0. This locks `sysroot_glibc_sanity()`.

