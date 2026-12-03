# neonatox-RLDispatcher (nrld)

Fake ELF dynamic linker para **hosts musl**. En lugar del clásico `gcompat`/`libgcompat.so`
(que emula glibc *dentro* del proceso musl), ejecuta binarios glibc con un **glibc real,
completamente aislado y autosuficiente** dentro de `/usr/lib/glibc6/`, sin contaminar el
entorno musl del host (sin mezclar dos libcs en un mismo proceso).

> **La idea**: reemplazar `gcompat` en sistemas musl por un glibc real aislado 100%,
> que resuelva sus propias librerías sin tocar `/usr/lib` del host.
> **La desventaja** (confesada): para apps complejas hay que instalar *casi media distro
> glibc* (GTK, Qt, ICU, fonts, dbus...) dentro del sysroot. 😄

- Solo **x86-64**, sin libc, syscalls raw (freestanding).
- Ruta instalada `/usr/lib/glibc6/` (sysroot glibc aislado); interp del sistema
  `/lib64/ld-linux-x86-64.so.2` → `nrld`.
- Comentarios y documentación en español.

---

## Los archivos y su propósito

| Archivo | Líneas | Rol |
|---|---|---|
| `nrld.c` | 36 | Punto de entrada: solo el stub de entrada `_start` (asm) que pasa el stack al `executor`. |
| `executor.c` / `.h` | 900 | Flujo principal: `argc/argv/envp/auxv`, `AT_EXECFN`, modo manual vs directo, guard no-ELF, build de `LD_LIBRARY_PATH`/`LD_PRELOAD`/`QT_PLUGIN_PATH`/`NEONATOX_*`, sanitización de `LD_*`, **modo raíz** (fork + swap de symlinks de `/lib64`) vs **modo usuario** (copia parcheada → loader glibc **in-process**), watchdog y limpieza de residuos, `--help`. |
| `utils.c` / `.h` | 225 | Runtime freestanding compartido: syscalls crudos `syscall0..4`, strings (`my_strlen/cpy/cat/cmp`), log por niveles a stderr (`print_msg`/`print_out`/`print_err`/`print_flush`), helpers de fichero/ruta (`file_exists`, `uint_to_str`, `read_at`, `resolve_path`, `get_directory`, `can_write_dir`) y `rm_rf`. |
| `elf_parser.c` / `.h` | 443 | Solo **formato ELF**: `e_ident`, `DT_NEEDED` (`PT_DYNAMIC`/`PT_LOAD`, vaddr→offset, leyendo cada cadena **por offset** sin cachear `.dynstr` en un buffer fijo), el parche de `EI_ABIVERSION` (AppImage/type-2) y la copia con `PT_INTERP` reescrito al loader real (con self-sweep de copias viejas). |
| `sysroot_manager.c` / `.h` | 630 | Política de aislamiento musl↔glibc: resolución de sonames (dir del binario + subdirs estándar + dirs extra + sysroot, con fallback **extralibfinder**), **sanidad del core del sysroot** (exige `libc.so.6` + loader glibc y detecta la firma musl), guard **transitivo** de `DT_NEEDED` (incluido el **límite interno de dirs extra** y el chequeo **ABI** de cada lib resuelta), copias parcheadas de NEEDED absolutos (`shadow`), lectura de `/etc/nrld.conf` (`key = value`) y registro de directorios extra de librerías. |
| `appimages.c` / `.h` | 450 | Soporte AppImage type-2 (extracción squashfs a `/tmp`, binario interno) + los walkers recursivos de directorios: libs internas, plugin Qt (`QT_PLUGIN_PATH`) y el barrido de extracciones viejas. |
| `nrld_paths.h` | 26 | Constantes de compilación compartidas: `NEO_SYSROOT`/`NEO_BINDIR` (overridables con `-D`), loader real, ruta del interp, dirs del sysroot, `GCONV_DIR`, proxy. |
| `proxy_readlink.c` | 984 | `LD_PRELOAD` que endereza `readlink("/proc/self/exe")` y aplica la aislación ABI en runtime (`dlopen` strict + estado del scan **por hilo** + crash diagnostics), **transparente bajo musl** (guard ABI: `dlopen("libc.so.6")==NULL` → pasa todo sin tocar nada). |
| `meson.build` / `meson_options.txt` | — | Build del proyecto (ver **Compilar**): `nrld` (executable freestanding static), `libnrld-proxy.so` (shared, `-ftls-model=initial-exec`), las variantes de test `nrld-lim2` (`-DMAX_EXTRA_DIRS=2`), `nrld-conf` (`-DNRLCONF_PATH=<build>/test-nrld.conf`) y `nrld-nosys` (`-DNEO_SYSROOT=<build>/fake-sysroot`), todas `install:false`; opción `-Dglibc_include=` para compilar el proxy con las cabeceras de otro árbol glibc (si el sysroot no las tiene, avisa y usa las del host con `Lmid_t` shimado); genera e instala `/etc/nrld.conf` + `/etc/profile.d/nrld-profile.sh` (plantillas con `@PLACEHOLDERS@`), symlink `/lib64/ld-linux-x86-64.so.2`, y los tests E2E + TSan. |
| `nrld.conf` | 16 | Plantilla de `/etc/nrld.conf` (host): `key = value` — `library_path` (LD_LIBRARY_PATH), `proxy` (LD_PRELOAD) y la clave `strict` (modo estricto global). |
| `nrld-profile.sh` | 29 | Plantilla de `/etc/profile.d/nrld-profile.sh`: exporta `LD_PRELOAD` **condicionalmente** si el proxy existe en el filesystem (evita errores en chroot) y `NEONATOX_SYSROOT`; **no** exporta `LD_LIBRARY_PATH` (se inyecta por nrld). Sirve para que las pestañas de Firefox/Brave hereden el proxy (ver **Uso**). |
| `scripts/post-install.sh` | 20 | Refresca el cache `ldconfig` del sysroot glibc (`-n` con los dirs del sysroot); no fatal, salta con `DESTDIR`. |
| `test/gen_probes.py` | 587 | Genera ELF64 x86-64 mínimos de prueba (struct-only, sin toolchain glibc): `need_vdpau` (NEEDED `libvdpau_trace.so.1`), `need_missing` (NEEDED inexistente), `need_multi` (varios DT_NEEDED: `libc.so.6` + 3 libs que solo viven en subdirs no estándar del sysroot — `vdpau/`, `gvfs/`, `cairo/` — para forzar 3 dirs extra distintos) y `need_far` (único NEEDED en offset > 256 KB de `.dynstr`, regresión del guard que truncaba `.dynstr`). |
| `test/run_tests.sh` | 231 | E2E (corre vía `meson test`): humo rc=0, sweep ≤1 copia oculta, strict vs default, proxy transparente bajo musl, **canal stdout limpio** (regresión de Investigación 05: nrld no escribe nada por defecto y el diagnóstico con `NRLD_DEBUG=3` va a stderr), **límite interno de dirs extra** (con `nrld-lim2`: aviso duro + lib reportada como faltante; con el límite real: rc=0), **parser de conf `key = value`** (`nrld-conf`: `log_level` 3/0 y `strict`), **NEEDED con offset > 256 KB** (`need_far`, sin falso `[OK]`) y **sysroot que no es glibc** (`nrld-nosys`: error claro, sin `execve`). |
| `test/tsan/tsan_dlopen.c` | 59 | Harness del test TSan: N hilos × N `dlopen()` concurrentes de la misma lib (8 × 500 `libm.so.6` por defecto), para sacar a luz la carrera del estado del scan strict. |
| `test/tsan/run_tsan.sh` | 145 | Test TSan (corre vía `meson test`): construye el harness y el proxy dos veces (globals vs TLS) con el toolchain glibc del sysroot, exige que la build con globals **sí** reporte la carrera y la build con TLS **no**, y que el veredicto single-thread no cambie. `SKIP` (77) si el sysroot no trae toolchain glibc/`libtsan`. |
| `test/tsan/tsan.supp` | 8 | Supresiones de TSan: silencia el ruido de glibc (el loader actualiza su link map desde varios hilos durante `dlopen`/`dlclose`). |
| `README.md` | — | Este documento. |
| `AGENTS.md` | — | Notas técnicas de la aislación musl↔glibc (restricciones, comportamientos conocidos). |

---

## nrld silencioso por defecto (--help)

`nrld` es **silencioso por defecto** (nivel 0: solo `[ERROR]`) y escribe TODO su
diagnóstico a **stderr**, nunca a stdout: a stdout vive la salida real del programa.
Un loader real (`ld.so`) no escribe a stdout; re-efectuarlo allí rompía protocolos
que capturan stdout (command substitution de `make`, `lto-wrapper`/`collect2`,
pipes glibc). El log se reactiva por proceso con `NRLD_DEBUG=<0-3>` o globalmente
con `log_level` en `/etc/nrld.conf`. Con `nrld --help` (o `-h`) se obtiene el
resumen completo (impreso en stdout, es salida pedida):

```text
NeonatoX RLDispatcher (nrld) -- fake glibc linker para hosts musl

Uso:
  nrld --help                        Muestra esta ayuda
  nrld BIN [ARGOS...]                Ejecuta BIN glibc sobre el sysroot
  nrld [--verbose|--quiet] BIN ...   Ajusta el log de la ejecucion
  (instalado como /lib64/ld-linux-x86-64.so.2: los binarios con ese
   PT_INTERP se ejecutan solos con ./BIN, sin invocar nrld a mano)

Que hace con BIN:
  1. Detecta el binario real (AT_EXECFN o argv[1]) y exige que sea ELF.
  2. Sanidad del sysroot: exige libc.so.6 y el loader glibc; si el
     sysroot es musl o esta incompleto, lo explica y sale (rc=1).
  3. AppImage type-2: extrae el squashfs a /tmp/nrld-appimage-<pid>/
     (sin FUSE, nunca escribe fuera de /tmp) y usa el binario interno
     mas sus dirs de librerias internas (lib/, usr/lib/<triplet>, ...).
  4. Guard transitivo de DT_NEEDED: verifica que cada libreria necesitada
     (y las de sus dependencias) resuelve dentro del sysroot glibc.
  5. Extralibfinder: si un soname falta en los dirs estandar, lo busca
     en subdirectorios no estandar del sysroot (gvfs/, pulseaudio/, ...)
     y anade ese dir a LD_LIBRARY_PATH / --library-path.
  6. Corrige DT_NEEDED absolutos creando copias parcheadas en
     /tmp/nrld-patch-<pid>/ (traducidos a soname resoluble por --library-path).
  7. Executa una copia parcheada (<base>-nrld-<pid>) de BIN en su
     propio directorio cuyo PT_INTERP apunta al loader glibc real (cargado
     in-process por el kernel): /proc/self/exe queda en el dir de la app,
     los hijos que re-ejecutan su propio binario funcionan. LD_PRELOAD con
     el proxy libnrld-proxy.so (scan strict de dlopen).

Configuracion (/etc/nrld.conf, lo escribe el instalador; key = value):
  library_path = <dirs>      LD_LIBRARY_PATH (default: dirs del sysroot)
  proxy        = <ruta>      LD_PRELOAD (default: NEO_BINDIR/libnrld-proxy.so)
  strict                      modo estricto global (sin env)
  log_level    = <0-3>       nivel de log global (ver 'Salida')

Modo estricto del sysroot (aislacion musl<->glibc):
  NEONATOX_STRICT_SYSROOT=1 ./BIN    falla limpio si falta algo
  echo strict > /etc/nrld.conf       hace estricto todo (sin env)
  (evita la mezcla de dos libcs en un proceso -> el SIGSEGV de strtod_l)

Variables de entorno que nrld importa/exporta:
  NRLD_DEBUG=<0-3>           log de ESTE proceso (0=off,1=warn,2=info,3=debug)
  NEONATOX_STRICT_SYSROOT   strict por env (0/1)
  NEONATOX_REAL_EXE         ruta real del binario (la lee el proxy)
  NEONATOX_PROXY            ruta del proxy a inyectar (test/avanzado; la
                            usa nrld en vez de NEO_BINDIR/libnrld-proxy.so)
  NEONATOX_SYSROOT          root del sysroot (la lee el proxy)
  NEONATOX_APPDIR           raiz extraida de un AppImage
  NEONATOX_DUMPENV          dump del entorno del hijo a /tmp (debug)
  (vars del proxy: NEONATOX_PROXY_LOG=<archivo> espejo a archivo de los
   mensajes [neonatox]; NEONATOX_CRASHDUMP=1 activa los crash handlers)
  QT_PLUGIN_PATH            dir del plugin de plataforma Qt (si aplica)

Salida (SILENCIO por defecto; diagnostico SOLO a stderr):
  nrld NO escribe a stdout: ahi vive la salida real del programa. Un
  loader real (ld.so) nunca escribe a stdout; re-escribirlo ahi rompia
  make $(shell ...), lto-wrapper/collect2 y los pipes glibc.
  Nivel 0: solo [ERROR] (default)   Nivel 1: + [ADV] avisos
  Nivel 2: + [INFO]/[OK]            Nivel 3: + [DEBUG] razonamiento
  Reactiva el log con NRLD_DEBUG=3 ./BIN, 'nrld --verbose BIN',
  o log_level = 3 en /etc/nrld.conf (global). --help si imprime (stdout).

Copyright (C) 2026 Carlos Sanchez. Licencia GPL v3.
```

> `--help`/`-h`, `--verbose`/`-v` y `--quiet`/`-q` solo actúan cuando se invoca
> `nrld` directamente (nunca como `PT_INTERP`, para no robarle esos flags a la app).

---

## Secciones de los archivos y qué resuelven

> `nrld` está dividido en módulos compilados por separado (uno por TU). Las
> dependencias van en una sola dirección: `utils` ← `elf_parser` ←
> `sysroot_manager` ← `appimages` ← `executor` ← `nrld` (entry). El estado
> compartido se expone con funciones de acceso (no con globales abiertos), de
> modo que cada módulo es dueño de sus datos.

### `utils.c`

| Sección | Qué resuelve |
|---|---|
| `syscall0..4` | Wrappers de syscalls crudos x86-64 (asm `syscall`), sin libc. |
| `my_strlen/cpy/cat/cmp`, `my_starts_with` | Strings sin libc. |
| `print_msg` / `print_out` / `print_err` + `g_log_level` | Log por niveles: `print_msg` = diagnóstico a **stderr** (silencio por defecto, ver `--help`), `print_out` = stdout (solo `--help`), `print_err` = errores duros a stderr siempre. El nivel se deriva del prefijo de cada línea (`[ERROR]`/`[ADV]`/`[INFO]`/`[OK]`/sin prefijo → debug). |
| `file_exists`, `uint_to_str`, `read_at` | Helpers de fichero. |
| `resolve_path`, `get_directory`, `can_write_dir` | Helpers de ruta (absoluta, directorio padre, permiso de escritura). |
| `rm_rf` | Borrado recursivo de un árbol (limpieza de extracciones AppImage y dirs de parches en `/tmp`). |

### `elf_parser.c`

| Sección | Qué resuelve |
|---|---|
| `read_eident`, `is_elf` | Lectura de la cabecera ELF y detección de la firma. |
| `copy_file_contents` | Copia de ficheros en chunks de 64 KB (para parchear). |
| `maybe_patch_abi_version` | Los ELF type-2/AppImage llevan `EI_ABIVERSION != 0` y el loader glibc los **rechaza**; crea copia parcheada en `/tmp/nrld-<pid>/` y ejecuta la copia (el original queda intacto). |
| `get_needed_names` | Parsea `DT_NEEDED` de un ELF (vía `PT_DYNAMIC`/`PT_LOAD`, vaddr→offset) y su `DT_SONAME`. Lee **cada cadena por offset** con `read_at` (máx. 256 B) en vez de cachear `.dynstr` en un buffer fijo: en binarios grandes (Electron, `.dynstr` ~858 KB) el truncado a 256 KB dejaba **todos** los NEEDED fuera y el guard reportaba `[OK]` en falso. |
| `make_interp_patched_copy` | Crea la copia parcheada `<base>-nrld-<pid>` en el dir del app (interp → loader real embebido al EOF, sin límite), con self-sweep de copias viejas (`nrld_copy_in_use` + `sweep_stale_interp_copies`: una copia se conserva solo mientras algún proceso vivo la tiene como `/proc/self/exe`). |

### `sysroot_manager.c`

| Sección | Qué resuelve |
|---|---|
| `resolve_lib_path` | Soname → ruta: dir del binario + subdirs estándar + `g_extra_libdirs` + sysroot; con fallback **extralibfinder**. Si el dir donde vive la lib no cabe en el array de dirs extra (`MAX_EXTRA_DIRS`, 64) **no devuelve la ruta**: avisa (`[ERROR] g_extra_libdirs lleno`) y la lib se reporta como **faltante** (el loader en runtime no la vería: mejor fallar limpio que mentir con un `[OK]`). |
| `find_lib_under` / `find_lib_in_sysroot` | **Extralibfinder**: localiza un soname faltante recursivamente en subdirectorios no estándar del sysroot (`gvfs/`, `pulseaudio/`, `engines-3/`, `dri/`...) y registra el dir para `resolve_lib_path` + `--library-path`. Nunca mira musl `/usr/lib`. |
| `create_shadow_copy` | `DT_NEEDED` con **ruta absoluta** (e.g. `libxul.so`): el loader ignora el path pero pierde la lib; se traduce a soname en una copia parcheada que `--library-path` sí resuelve. |
| `scan_missing_libs` / `check_needed_libs` | Guard **transitivo** de cobertura NEEDED (BFS con visited, ciclo/dedup acotado a 512): recorre los `DT_NEEDED` de cada lib que resuelve dentro del sysroot. Cada lib resuelta se comprueba además por **ABI**: si declara `NEEDED libc.so` es un build **musl** y se cuenta como faltante (`[ADV] Libreria musl dentro del sysroot glibc`), porque cargarla bajo glibc mezclaría dos libcs. |
| `sysroot_load_conf` | Lee `/etc/nrld.conf` (host, lo escribe el instalador) por raw syscalls con parser **por líneas** (`key = value` o `key=value`): `library_path`/`proxy` (overrides de LD_LIBRARY_PATH/LD_PRELOAD), token `strict` → todas las apps estrictas sin prefijo env, y `log_level` (nivel de log global, sustituible por `NRLD_DEBUG` por proceso). El parser anterior partía por espacios y no veía el `=` de `key = value`: `log_level`/`library_path`/`proxy` se ignoraban en silencio. |
| `sysroot_glibc_sanity` | Sanidad del **core** del sysroot, llamada al arranque antes de extraer/copiar: exige `libc.so.6` y `ld-linux-x86-64.so.2` presentes y ELF. Si faltan, imprime un `[ERROR]` intuitivo (nombra lo que falta y detecta la firma musl: `ld-musl-*` o `libc.so` ELF) y nrld sale con `rc=1` **sin intentar ningún `execve`**. Sustituye los dos ENOENT crípticos (`execve de la copia falló` / `execve falló con código 2`). |
| `sysroot_*_extra_libdir*`, `append_lib_subdirs` | Registro de directorios extra de librerías (AppImage interno, subdirs no estándar) y montaje de la lista `:` para `LD_LIBRARY_PATH`. `append_lib_subdirs` es **acotado** (`bufsz`): si el buffer se llena avisa y deja de añadir (nunca desborda; un dir fuera del `LD_LIBRARY_PATH` es un dir que el loader no ve). |

### `executor.c`

| Sección | Qué resuelve |
|---|---|
| `nrld_main` | Entrada: `argc/argv/envp/auxv`, `AT_EXECFN`, modo manual (`nrld BIN`) vs directo (`PT_INTERP`), guard no-ELF, lectura de conf, **sanidad del core del sysroot** (aborta con error claro si no es glibc), build de `LD_LIBRARY_PATH`/`LD_PRELOAD`/`QT_PLUGIN_PATH`/`NEONATOX_REAL_EXE`/`NEONATOX_SYSROOT`, sanitización de `LD_*`, y el **modo raíz** (fork + swap de symlinks de `/lib64`) vs **modo usuario** (`make_interp_patched_copy` → exec de la copia parcheada con el loader in-process; fallback al exec directo del loader real si no hay `PT_INTERP` o el dir no es escribible). |
| `cleanup_run_residue` + watchdog | Antes del `execve` de la copia, nrld fork un **watchdog** que espera (poll `kill(getppid(),0)` + `/proc/<pid>/stat` a 30 ms) a que la app muera y borra los residuos del run: la copia `<base>-nrld-<pid>`, el dir ABI `/tmp/nrld-<pid>`, la extracción AppImage y los parches de DT_NEEDED absolutos — nada queda tras salir con normalidad (verificado: corridas repetidas dejan 0 copias). El self-sweep sigue como red de seguridad (kill/Ctrl-C matan al grupo antes de limpiar). |
| `launcher_bin_redirect` | Launcher estilo mozilla (`firefox`/`firefox-bin`, `thunderbird`...): el launcher es un ELF pequeño que deriva el binario real con `readlink("/proc/self/exe")` + `"-bin"`. En modo usuario `/proc/self/exe` es la copia `<base>-nrld-<pid>`, así que la derivación da `<base>-nrld-<pid>-bin` → `Exec failed with error: No such file or directory` (regresión Firefox moderno + ESR). Si existe el hermano `<base>-bin` (ELF) en el mismo dir, nrld ejecuta directamente ese binario real saltándose el launcher. Solo en modo usuario; en modo ROOT el launcher corre nativo y resuelve bien. |
| `print_usage_help` | El `--help` (stdout, es salida pedida). |

### `appimages.c`

| Sección | Qué resuelve |
|---|---|
| `get_squashfs_offset` | Escaneo **inverso** del magic `"hsqs"` (búsqueda del último squashfs embebido). |
| `is_appimage` | `EI_ABIVERSION != 0` + squashfs presente. |
| `name_is_so`, `dir_has_so` | Detección de `.so` (con versiones `.so.1.2.3`). |
| `collect_libdirs_rec` | Recorre la raíz extraída (profundidad ≤3) y registra los dirs que contienen `.so` en el sysroot manager. |
| `collect_qt_plugins_rec` | Busca el dir `platforms/` que contiene `.so` (plugin de plataforma Qt) → `QT_PLUGIN_PATH`. **Buffer local por llamada**: un buffer compartido rompía los hermanos tras una recursión profunda (no llegaba a `usr/bin`). |
| `find_elf_exec_in`, `find_internal_bin` | Descubre el binario interno del AppImage: **AppRun symlink→ELF** (OCAT) y **AppRun script `#!`** (se execa tal cual con `APPDIR`/`APPIMAGE`; el shell lanza el ELF real) son entradas canónicas. Un `AppRun` **ELF plano NO se prioriza** (launchers tipo OpenShot rompen al correr pelados: ncurses TUI + `.desktop`): se cae a `*.bin`, `usr/bin` y ELF top-level (nunca una `.so`). |
| `extract_appimage` | `unsquashfs` del host (musl) hacia `/tmp/nrld-appimage-<pid>/` + recolección de dirs de libs. Antes de extraer, `sweep_stale_appimage_dirs` borra las extracciones viejas que ningún proceso vivo referencia (exe/cwd en `/proc/*`): cada AppImage deja ~600 MB, sin esto `/tmp` se llena. |
| Vía `AppRun` script en `executor.c` | Cuando el binario interno es un script, nrld lo execa **directo** (sin loader/copia) con el env heredado + `APPDIR=<raiz>` + `APPIMAGE=<AppImage>`, igual que el runtime real. El script execa el ELF interno, que **re-entra a nrld** como interp de un binario normal ya extraído → modo usuario estándar (copia parcheada). Fix de AppImages tipo Heroic (antes se elegía la primera ELF top-level, p. ej. `libvulkan.so.1`, y se ejecutaba el loader con la `.so`). |

### `proxy_readlink.c`

| Sección | Qué resuelve |
|---|---|
| Guard ABI musl (`g_glibc_host`) | En `init_proxy`: `dlopen("libc.so.6", RTLD_NOW)` devuelve NULL bajo musl → el proxy **se vuelve transparente** (readlink/dlopen/dlmopen delegan sin tocar nada, sin crash handlers). Solo en procesos con glibc real activa la interposición, para no romper los binarios musl del host con el `LD_PRELOAD` del perfil. |
| `readlink("/proc/self/exe")` | Solo reescribe cuando el kernel apunta al loader (modo cargador-as-main, sin copia parcheada) → devuelve `NEONATOX_REAL_EXE`. En modo usuario (copia con PT_INTERP parcheada) el `/proc/self/exe` del kernel YA es la app: reescribirlo a `NEONATOX_REAL_EXE` (el binario original) rompe la resolución recursiva de Chromium/Electron (SIGTRAP/NOTREACHED en arranque, verificado live). El modo se detecta una vez en `init_proxy` con un `readlink` crudo de `/proc/self/exe`: si el basename es `ld-*` → loader-as-main (red de seguridad); si es la app → no se toca la respuesta del kernel. |
| `derive_allow_dir`, `is_allowed_path` | Dirs permitidos: `/usr/lib/glibc6/*` (`under_sysroot`, root desde `NEONATOX_SYSROOT`), `NEO_BINDIR` (el proxy/librarys propias), el dir del exe real, `NEONATOX_APPDIR` y el propio loader glibc del rtld. |
| `redirect_to_sysroot` | Reencamina `dlopen("/usr/lib/...")` a la copia glibc del sysroot si existe (mismo path relativo). |
| `dlopen`/`dlmopen` interposición | Solo strict: tras cada `dlopen` escanea **todo el link-map** (`dl_iterate_phdr`); si algo resuelve fuera del sysroot (musl) → `dlclose` + `NULL` + mensaje `[neonatox] Falta la libreria...`. Cubre árboles cargados en runtime (el `libxul` de Firefox). |
| **Scrub de env en exec (hijos musl)** | Interpone `execve`/`execv`/`execvp`/`execvpe`/`fexecve`/`posix_spawn`/`posix_spawnp`: si el **destino es musl** (ELF con interp `ld-musl-*` o shebang `#!` cuyo intérprete sea musl), retira `LD_LIBRARY_PATH` y `LD_PRELOAD` del `envp` antes de delegar (el destino real — resuelto por PATH si es nombre sin `/` — se inspecciona con `open`+`pread` sin crear FDs residuales). Fix del crash GTK/OpenCode (app glibc → `bwrap`/glycin musl heredaba `LD_LIBRARY_PATH` glibc → `Error relocating libcap.so.2: __isoc23_strtoul` → exit 127). **Seguro en ambos sentidos**: los hijos glibc conservan el env (re-entran a nrld por interp, que re-inyecta `LD_*`) y los musl no se contaminan. *Gap documentado:* `execl*` y `execveat` no están interpuestos (la app debe exportar un `envp`; `execl*` construye el envp interno — resolvería igual vía libc, pero no se filtra). Ver sección *Scrub de LD\_\* en exec*. |
| Verdict cache | Cache **por hilo** (TLS) de los veredictos "permitido": una ruta verificada no se vuelve a comparar en los próximos scans **de ese hilo**. Bounded (512 entradas × 320 B = 160 KB de TLS por hilo) y FIFO. NO evita el walk del link map (`dl_iterate_phdr` se llama en **cada** scan): solo ahorra las comparaciones de `is_allowed_path` por objeto ya verificado. Con `-DNRLD_VERDICT_CACHE_MAX=0` el cache desaparece (TLS de 4 KB/hilo, mismo veredicto). |
| Estado del scan strict en TLS | `found_bad`/`bad_path`/`verdict_cache` son **por hilo** (`__thread`, ver `struct scan_state`). Como globales, dos hilos con `dlopen` concurrente (Chromium) se pisaban: data race y, peor, el `found_bad = 0` de un hilo **borraba el veredicto de otro** (un rechazo estricto se perdía en silencio → la app cargaba la lib musl → mezcla de ABI → SIGSEGV). El proxy se compila con `-ftls-model=initial-exec` (acceso directo, sin `__tls_get_addr`). `-DNRLD_SCAN_TLS=0` recompila el estado como globales: solo lo usa el test TSan, que reproduce así la carrera del código previo. |
| Crash diagnostics (`NEONATOX_CRASHDUMP=1`) | Handlers SIGSEGV/SIGABRT/SIGBUS/SIGILL/SIGFPE: dump del módulo+offset (vía `/proc/self/maps`) y de librerías musl mapeadas. |
| `NEONATOX_PROXY_LOG` / `NEONATOX_DUMPENV` | Espejo a archivo de los mensajes `[neonatox]` (no a stderr, para no ensuciar) y dump del entorno a `/tmp/neonatox-env-<pid>.txt`. |

---

## Compilar

Vía **meson** (recomendado: genera también `/etc/nrld.conf`, `/etc/profile.d/nrld-profile.sh`,
el symlink del interp y el test E2E):

```bash
meson setup build --prefix=/usr        # opciones: -Dglibc_sysroot=... -Dglibc_include=...
meson compile -C build
meson test -C build                    # E2E (no necesita root)
sudo meson install -C build            # root: instala + symlink + ldconfig del sysroot
```

> **nrld no necesita glibc para compilarse** (es freestanding: un TU por
> módulo, sin libc). Solo `libnrld-proxy.so` usa tipos GNU de libc, y de todas
> las cabeceras glibc solo falta `Lmid_t` en musl (`typedef long int Lmid_t`,
> ya shimado en `proxy_readlink.c`). Por eso el build funciona **aunque el
> sysroot esté vacío**: si `<glibc_sysroot>/usr/include` no existe, se compila
> con las cabeceras del host y se emite un `WARNING` (el binario sigue
> apuntando a `NEO_SYSROOT` para runtime). Si prefieres las cabeceras glibc
> reales, apunta a otro árbol glibc sin cambiar el `NEO_SYSROOT`:
>
> ```bash
> meson configure build -Dglibc_include=/ruta/al/arbol-glibc/usr/include
> sudo meson install -C build
> ```
>
> Verificado: la `.so` sale con la **misma interfaz de símbolos** (y sin
> `DT_NEEDED`) compilando con cabeceras glibc o con las del host.

> El E2E asume un sysroot glibc **poblado** (casos 1–8 usan libs reales del
> sysroot). Los casos 9/10/11 usan una conf del build y variantes con sysroot
> fake, así que no dependen de `/etc` ni del sysroot real. Con el sysroot
> vacío/`musl` los casos que lo tocan fallan con el error de sanidad
> (que es exactamente el comportamiento esperado de nrld).

O receta **manual** (mismos binarios, sin conf/perfil/symlink automático):

```bash
# 1. Proxy (sin libc: deja símbolos undefined, los resuelve glibc en runtime)
#    Opcional -I<arbol-glibc>/usr/include; sin el usa las cabeceras del host
#    (Lmid_t va shimado en proxy_readlink.c).
gcc -nostdlib -shared -fPIC -ftls-model=initial-exec -o libnrld-proxy.so \
    proxy_readlink.c

# 2. Fake loader (freestanding, sin libc) -- un TU por modulo
gcc -nostdlib -static -ffreestanding -fno-stack-protector -O2 -s \
    -o nrld \
    nrld.c utils.c elf_parser.c sysroot_manager.c appimages.c executor.c
```

> `-I<arbol-glibc>/usr/include` (opcional): cabeceras glibc para el proxy
> (definen `Lmid_t`). No hace falta: sin ellas se compila con las del host
> porque `Lmid_t` va shimado (`#ifndef __GLIBC__`), y la `.so` resultante tiene
> la misma interfaz de símbolos. El build meson expone lo mismo con
> `-Dglibc_include=<ruta>/usr/include` (si no, avisa y usa las del host).
> (En el build meson, `NEO_SYSROOT`/`NEO_BINDIR` se pasan con `-D`; en la receta
> manual valen sus defaults `-DNEO_SYSROOT="/usr/lib/glibc6"`,
> `-DNEO_BINDIR="/usr/lib/neonatox"`.)
> El build meson genera además `nrld-lim2` (el mismo binario con
> `-DMAX_EXTRA_DIRS=2`, `install:false`): es solo para el E2E, que lo usa para
> ejercitar el guard de "g_extra_libdirs lleno" (ver `test/run_tests.sh`, caso 8).
> En la receta manual se obtiene igual con
> `-DMAX_EXTRA_DIRS=2` (el header lo pisa con un `#ifndef`).
> Para los casos 9 y 11 el build genera también `nrld-conf`
> (`-DNRLCONF_PATH=<build>/test-nrld.conf`) y `nrld-nosys`
> (`-DNEO_SYSROOT=<build>/fake-sysroot`), así el E2E ejercita el parser de conf y
> el error de sysroot no-glibc sin tocar `/etc` ni el sysroot real
> (`NRLCONF_PATH` también es `#ifndef`).
> `-nostdlib` en el proxy: si se enlazara con el `gcc` musl del host emitiría
> `NEEDED [libc.so]` (soname musl) → "invalid ELF header" en el loader glibc.
> El proxy debe compilarse **sin** libc del host y con `-fno-stack-protector`
> ausentes → símbolos ambiguos quedan como undefined legítimos que glibc resuelve
> en runtime (en meson, `b_lundef=false`).
> `-ftls-model=initial-exec` en el proxy: el estado del scan strict es TLS por
> hilo y el proxy es **siempre `LD_PRELOAD`** (nunca `dlopen`): con
> initial-exec el acceso es directo (sin `__tls_get_addr`) y el bloque TLS
> (160 KB) queda en el área TLS estática. *Restricción:* un `dlopen` de este
> `.so` fallaría con "cannot allocate memory in static TLS block" (el
> surplus estático de glibc son 512 B).

## Instalar (requiere root)

```bash
sudo meson install -C build
```

Instala y deja listo:

- `/usr/lib/neonatox/nrld` y `/usr/lib/neonatox/libnrld-proxy.so` **(en el host,
  fuera del sysroot)**.
- `/etc/nrld.conf` (host) — generado desde la plantilla `nrld.conf`; strict
  global con `echo strict | sudo tee -a /etc/nrld.conf`.
- `/etc/profile.d/nrld-profile.sh` — env del perfil (ver **Uso**).
- symlink `/lib64/ld-linux-x86-64.so.2` → `/usr/lib/neonatox/nrld` (el kernel
  carga nrld como interp).
- post-install: refresca el cache `ldconfig` del sysroot glibc.

**Migrar desde el layout viejo** (mezclas de `/usr/lib/glibc6/usr/bin/nrld`,
`/usr/lib/glibc6/lib/libnrld-proxy.so` y `/usr/lib/glibc6/etc/nrld.conf` existentes
**después** de instalar el nuevo, porque el re-install repointa el symlink de
`/lib64`):

```bash
sudo rm -f /usr/lib/glibc6/usr/bin/nrld \
           /usr/lib/glibc6/lib/libnrld-proxy.so \
           /usr/lib/glibc6/etc/nrld.conf
```

En vez de `meson install`, la instalación manual equivale a:

```bash
sudo install -o root -m755 nrld /usr/lib/neonatox/nrld
sudo install -o root -m644 libnrld-proxy.so /usr/lib/neonatox/libnrld-proxy.so
sudo ln -svf /usr/lib/neonatox/nrld /lib64/ld-linux-x86-64.so.2
sudo install -o root -m644 nrld.conf /etc/nrld.conf   # ajustar librerías si no son las default
sudo install -o root -m644 nrld-profile.sh /etc/profile.d/nrld-profile.sh
```

---

## Scrub de LD\_\* en exec: los hijos musl no heredan el env glibc

**El crash (raíz verificada):** una app glibc bajo nrld tiene
`LD_LIBRARY_PATH=.:/usr/lib/glibc6/usr/lib:/usr/lib/glibc6/lib` + `LD_PRELOAD=<proxy>`
en su entorno (necesarios para su loader in-process). Si esa app spawna un binario
**musl** (el `bwrap` de los sandboxes glycin, un shell, `git`, ...) pasándole su
`envp` tal cual, el loader musl del hijo busca `libcap.so.2`/`libreadline`/... en
los dirs glibc → `Error relocating ... __isoc23_strtoul: symbol not found` →
exit 127 → la app muere con una aserción GTK (`Gtk:ERROR ... ensure_surface_for_gicon`
en OpenCode) o con "process exited with status 1" a medias. Fue también el
mecanismo del `git` roto.

**El fix (en `libnrld-proxy.so`, sección "Scrub de env en exec"):** el proxy
interpone las familias `execve*` y `posix_spawn*`. Antes de delegar al `execve`
real, decide si el **destino es musl**:

- ELF con `PT_INTERP` `ld-musl-*` (se inspecciona con `open`+`pread` del destino:
  ruta absoluta, o resuelta vía `PATH` cuando argv[0] no tiene `/`);
- o `#!` cuyo intérprete sea musl (un nivel).

Si el destino es musl → copia el `envp` **sin** `LD_LIBRARY_PATH` ni `LD_PRELOAD`
(solo esas dos; el resto — incluido lo que la app quiera pasar — queda intacto).
Si es glibc (o no se pudo determinar) → `envp` original sin tocar.

**Por qué es seguro en ambos sentidos:** los hijos **glibc** re-entran a nrld por
su `PT_INTERP` (copia parcheada con interp real o interp del sistema) y nrld
**re-inyecta** `LD_LIBRARY_PATH`/`LD_PRELOAD` según su config → el scrub no les
quita nada efectivo. Los hijos **musl** reciben su env limpio → nunca mezclan
libcs. El `LD_PRELOAD` del proxy tampoco se carga ya en musl (guard ABI de
`init_proxy`), y con el scrub ni siquiera llega a intentarse.

**Gap documentado:** `execl`/`execlp`/`execle` y `execveat` **no** están
interpuestos (glibc los rutas todos por `execve` internamente, pero el `envp`
que construyen es interno al wrapper: nuestra interposición no los ve pasar;
`execveat` no tiene wrapper libc estándar). Una app que spawnee musl vía `execl*`
seguiría filtrando el env — la mitigación práctica es que las apps en este
ecosistema usan `execve`/`posix_spawn` (GLib/Rust lo hacen).

**Corridas de prueba (E2E):** `test/run_tests.sh` casos 6 y 7 — probes ELF
generados por `test/gen_probes.py` (payload que llama `execve` vía PLT real,
no `syscall` crudo, para que la interposición **se ejerza**):

- caso 6: hijo musl (`/bin/sh`) arranca limpio: salida exacta `L= P= FOO=bar`
  (sin `LD_*` glibc, la variable propia sobrevive);
- caso 7: hijo glibc (`env_dump`) conserva el env completo (`FOO=bar`).

Los tests apuntan al proxy del build con `NEONATOX_PROXY=<ruta>` (override que
nrld importa para su `LD_PRELOAD`: env > conf > default), así se valida el binario
fresco sin `sudo meson install`.

## Uso

`nrld` es el interp del sistema (`/lib64/ld-linux-x86-64.so.2` → nrld), así que el kernel lo
carga solo: `./firefox`, `./othello-app`, `./AppImage...`. Modo estricto global:

```bash
echo strict | sudo tee -a /etc/nrld.conf
```

**Pestañas de Firefox/Brave (proxies de contenido):** con el modo usuario, la
copia parcheada `<base>-nrld-<pid>` hereda `LD_PRELOAD`/`LD_LIBRARY_PATH` solo
en arranque directo — el sandbox de contenido quita el `LD_PRELOAD` a los
procesos hijo. El perfil exporta el entorno para que los hijos lo hereden de la
shell:

```bash
source /etc/profile.d/nrld-profile.sh            # login shells ya lo hacen solos
echo 'source /etc/profile.d/nrld-profile.sh' >> ~/.bashrc   # shells interactivas de escritorio
```

En strict (env `NEONATOX_STRICT_SYSROOT=1` o `nrld.conf`): falla limpio (exit 1) si falta
cualquier dependencia `DT_NEEDED` (guard transitivo) o si un `dlopen` en runtime resolvería a
una build musl de `/usr/lib` — en vez del SIGSEGV de mezcla de libcs en `strtod_l`.
El proxy es **transparente bajo musl**: el mismo `LD_PRELOAD` global del perfil no rompe
los binarios musl del host (ver `test/run_tests.sh`, caso 4).

### El sysroot debe ser glibc (no un userland musl)

`/usr/lib/glibc6` tiene que contener un **userland glibc** (su propio loader y
`libc.so.6`). Poblar el sysroot desde el repo **musl** del host (el error de capa 8
del bootstrap con nhopkg) deja un sysroot donde `libc.so.6` y
`ld-linux-x86-64.so.2` no existen: ninguna app glibc puede arrancar. Antes el fallo
salía como `[OK] Todas las NEEDED` seguido de dos `execve` ENOENT; ahora se detecta al
arranque y se explica:

```text
[ERROR] El sysroot no es glibc (o esta incompleto): /usr/lib/glibc6
[ERROR] Parece un userland musl o una instalacion a medias; sin glibc
[ERROR] las aplicaciones glibc no pueden arrancar.
[ERROR]   falta el loader glibc: /usr/lib/glibc6/usr/lib/ld-linux-x86-64.so.2
[ERROR]   falta libc glibc:      /usr/lib/glibc6/usr/lib/libc.so.6
[ERROR]   encontrado loader musl: /usr/lib/glibc6/usr/lib/ld-musl-x86_64.so.1
[ERROR] Repuebla el sysroot con builds glibc (revisa el repo de nhopkg
[ERROR] y el bind-mount) y vuelve a intentarlo.
```

El chequeo sustituye/repuebla, **no fusiona**: los sonames colisionan (`libc.so`,
`libm.so`, ...) y mezclar builds musl y glibc en el mismo árbol reproduce la mezcla de
dos libcs. Además de `libc.so.6` + loader, el guard transitivo verifica la **ABI** de
cada lib resuelta: una lib del sysroot que declara `NEEDED libc.so` es musl y se
reporta como faltante (`[ADV] Libreria musl dentro del sysroot glibc`), en vez de dar
un `[OK]` falso.

---

## Test TSan del scan strict (data race del estado del scan)

El scan strict del proxy (el que recorre el link map tras cada `dlopen`) mantiene su
estado —`found_bad`, `bad_path`, `verdict_cache`— que **se mutaba desde `dlopen`
concurrente** (Chromium abre libs en paralelo). Con estado global eso es un data race y,
peor, un bug funcional: el `found_bad = 0` de un hilo **borraba el veredicto de otro**
(un rechazo estricto se perdía en silencio y la app acababa cargando la build musl →
mezcla de ABI → SIGSEGV). El estado es ahora **por hilo** (`__thread`).

`test/tsan/` comprueba las tres cosas:

| Caso | Qué exige |
|---|---|
| 1. estado en **globales** (`-DNRLD_SCAN_TLS=0`, el código previo) | TSan **tiene que** reportar la carrera (si no, el detector no serviría y el test sería vacío) |
| 2. estado en **TLS** (el fix) | **ninguna** carrera; el harness completa las 8×500 `dlopen` |
| 3. veredicto **single-thread** | sin cambios: una lib dentro del sysroot se permite, una fuera se rechaza con el mismo mensaje |

```bash
meson test -C build                      # e2e + tsan
bash test/tsan/run_tsan.sh "$PWD"         # solo el tsan
```

Detalles del entorno que el test resuelve (y que son fáciles de no ver):

- El host es musl y su `gcc` **no** puede construir binarios glibc con TSan, pero el
  sysroot trae un toolchain glibc completo: `/usr/lib/glibc6/usr/bin/gcc` (15.2.0) +
  `libtsan.so`. Sin ellos el test hace **SKIP** (77). Esto desbloquea la "limitación
  conocida" que tenía el README: por fin hay binarios de test glibc de verdad.
- El sysroot no trae los symlinks de enlazado (`libc.so`, `libgcc_s.so`…): el script
  los crea en un dir privado. El binario se ejecuta con el loader **real** del sysroot
  (`ld-linux-x86-64.so.2 --library-path …`), no con `/lib64` (que en este host apunta a
  nrld).
- **`symbolize=0` es obligatorio**: el symbolizer de TSan hace `fork`/`exec` y se
  cuelga (deadlock) con el lock del loader cuando hay `dlopen` concurrente. Los offsets
  del reporte se simbolizan **offline** con `addr2line` (el test imprime
  `verdict_cached`/`verdict_add`/`dlopen_pulled_musl` de la carrera detectada).
- `test/tsan/tsan.supp` silencia el ruido de glibc (`_dl_find_object_update`: el loader
  actualiza su link map desde varios hilos; no es código nuestro).

---

## Estado actual

- **Sysroot** `/usr/lib/glibc6/`: core glibc + libstdc++/libgcc_s + **pila GUI base** glibc
  (gtk, gdk-pixbuf, pango, cairo, glib2/gobject/gio, atk, ICU, X11/*xcb, dbus, libpulse,
  avahi, openssl, libjxl, turbojpeg, gvfs, ...) en `/usr/lib/glibc6/usr/lib`, más libs en
  subdirectorios no estándar (`gvfs/`, `pulseaudio/`, `engines-3/`, `gconv/`, `dri/`,
  `systemd/`, `ossl-modules/`, `pkcs11/`, `security/`, `audit/`, `cairo/`,
  `libcanberra-0.30/`, `tinysparql-3.0/`, `vdpau/`, `gbm/`).
- **Extralibfinder** validado E2E: un ELF con `NEEDED libvdpau_trace.so.1` (que solo existe en
  `/usr/lib/glibc6/usr/lib/vdpau/`) se resuelve en strict (`[OK]`) y el dir del subdir entra en
  `LD_LIBRARY_PATH` → la app corre (rc=0).
- **Límite interno de dirs extra (`MAX_EXTRA_DIRS`, 64)**: el extralibfinder registraba el dir
  donde vivía la lib solo si cabía en `g_extra_libdirs`; si el array estaba lleno lo descartaba
  **en silencio** y devolvía "resuelta" → el guard decía `[OK]` y el loader en runtime no
  encontraba la lib (`cannot open shared object file`). Ahora `resolve_lib_path` **no devuelve
  la ruta** si no puede registrar el dir: avisa `[ERROR] g_extra_libdirs lleno` y la lib se
  reporta como **faltante** (en strict → `Sysroot glibc incompleto`, rc=1). El mismo aviso se
  emite en el scan de libs internas de AppImage, y `append_lib_subdirs`/`LD_LIBRARY_PATH` son
  **acotados** (64 KB) para que un desbordamiento no recorte rutas en silencio.
  E2E: caso 8 de `test/run_tests.sh` (variante `nrld-lim2` con el límite a 2).
- **OpenShot 4.0.0** (AppImage): arranca completo bajo Xvfb con strict (Qt `xcb` cargado vía
  `QT_PLUGIN_PATH`, sin `[neonatox] Falta`). El plugin Qt se detectó tras arreglar el buffer
  compartido del scan recursivo.
- **Firefox**: antiguo y moderno ejecutan correctamente bajo nrld, incluyendo pestañas que re-ejecutan su propio binario; ESR verificado. **OCAT**: abre. **Brave**: ejecuta completo con el proxy activo (verdict-cache y readlink gate funcionando).
- **Procesos hijo que re-ejecutan su binario (pestañas Firefox/Brave)**: fail-mode clásico
  era "process N exited with status 1" (el hijo resolvía `/proc/self/exe` por una vía que
  sortea el `LD_PRELOAD` del proxy y, bajo el esquema viejo loader-as-main, re-ejecutaba el
  loader como programa → glibc lo rechazaba como app). Corregido con el modo usuario actual:
  el hijo re-ejecuta la copia patcheada `<base>-nrld-<pid>` que queda en el dir del app
  (`PT_INTERP` → loader real, kernel in-process), glibc-natural, sin nrld ni interposición.
  La copia parcheada se mantiene en el dir tras el arranque (los hijos la re-ejecutan);
  tiene nombre legible (`<base>-nrld-<pid>`). Cada ejecución deja una, y la
  siguiente ejecución del mismo `<base>` **barre las copias
  viejas** (solo se conserva la que aún es `/proc/self/exe` de un proceso vivo, p. ej. una
  instancia concurrente). Sobrevive a lo sumo una copia obsoleta por `<base>`, limpiada por
  la siguiente ejecución.
- **Scrub de `LD_*` en exec hacia hijos musl (fix crash GTK de OpenCode)**: la app
  `ai.opencode.desktop` spawneaba `bwrap` (glycin) con su `envp` glibc heredado →
  `Error relocating libcap.so.2: __isoc23_strtoul` → exit 127 → `Gtk:ERROR` (abort).
  Resuelto interponiendo `execve*`/`posix_spawn*` en el proxy (retira
  `LD_LIBRARY_PATH`/`LD_PRELOAD` solo si el destino es musl; shebang `#!` musl cuenta).
  Verificado live: sin proxy / con el proxy viejo instalado el `bwrap` revienta con
  `libcap.so.2: __isoc23_strtoul`; con el proxy fresco del build, `bwrap` corre
  (usage normal). E2E: tests 6/7 de `test/run_tests.sh` (7/7 OK).
- **Refactor build/config/host (`main` actual)**: sysroot `/usr/lib/glibc6` como default
  compile-time (`NEO_SYSROOT`, no runtime); binarios y config en el **host**
  (`/usr/lib/neonatox/`, `/etc/nrld.conf`, `/etc/profile.d/nrld-profile.sh`) fuera del
  sysroot; copias legibles `<base>-nrld-<pid>`; proxy con **guard ABI musl** (transparente
  bajo musl, activo solo bajo glibc). Build con **meson** (`meson setup|compile|test|install`)
  manteniendo la receta gcc manual. **E2E en `meson test`** sobre ELF64 mínimos generados por
  `test/gen_probes.py` (estructura a mano, sin toolchain glibc en el host): humo rc=0,
  sweep ≤1 copia, strict vs default y proxy-musl-transparente — todo verde.
- **Data race del scan strict (fix)**: el estado del scan (`found_bad`, `bad_path`,
  `verdict_cache`) era **global** y se mutaba desde `dlopen` concurrente (Chromium):
  data race y bug funcional (el `found_bad = 0` de un hilo borraba el veredicto de otro →
  un rechazo estricto se perdía en silencio → la app cargaba la lib musl → mezcla de ABI).
  Ahora es **por hilo** (`__thread`, `struct scan_state`) y el proxy se compila con
  `-ftls-model=initial-exec` (el proxy es siempre `LD_PRELOAD`, así que su bloque TLS
  —160 KB— queda en el área estática). `VERDICT_CACHE_MAX` 2048 → 512 (footprint del
  TLS por hilo); con `-DNRLD_VERDICT_CACHE_MAX=0` el cache desaparece (4 KB/hilo, mismo
  veredicto). **E2E**: `test/tsan/run_tsan.sh` (test `tsan` de `meson test`): 8 hilos ×
  500 `dlopen("libm.so.6")` → la build con globals reporta la carrera, la build con TLS
  no reporta ninguna, y el veredicto single-thread es idéntico.
- **Limitación conocida**: el toolchain musl del host no puede construir binarios dinámicos
  glibc de test (`libc.a` sin `_init`/`_fini`); los flujos end-to-end de dlopen se validan con
  los artefactos prácticos reales (los probes de `gen_probes.py` se escriben a mano).
  *Salvedad:* el **sysroot sí trae un toolchain glibc** (`/usr/lib/glibc6/usr/bin/gcc`
  15.2.0 + `libtsan.so`), con el que el test TSan construye de verdad binarios glibc
  (el E2E histórico sigue con los probes a mano).

---

## Copyright

Copyright (C) 2026 **Carlos Sánchez** — licencia **GPL v3**.

Parte del ecosistema **neonatox**.
