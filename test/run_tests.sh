#!/bin/bash
# E2E tests for nrld (neonatox-RLDispatcher).
# Usage: run_tests.sh <nrld> <proxy> <srcdir> [nrld-lim2] [nrld-conf] \
#                     [conf-path] [nrld-nosys] [nosys-root]
#   nrld-lim2:  nrld compilado con -DMAX_EXTRA_DIRS=2 (variante de meson,
#               install:false). Caso 8: agotar el limite de dirs extra.
#   nrld-conf:  nrld compilado con -DNRLCONF_PATH=<conf-path>. Caso 9.
#   nrld-nosys: nrld compilado con -DNEO_SYSROOT=<nosys-root> (vacio). Caso 11.
set -u

if [ $# -lt 3 ] || [ $# -gt 8 ]; then
    echo "uso: $0 <nrld> <proxy> <srcdir> [nrld-lim2] [nrld-conf] [conf-path] [nrld-nosys] [nosys-root]" >&2
    exit 2
fi

NR="$1"; PROXY="$2"; SRCDIR="$3"
NR_LIM2="${4:-}"; NR_CONF="${5:-}"; CONF_PATH="${6:-}"
NR_NOSYS="${7:-}"; NOSYS_ROOT="${8:-}"

if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP: python3 requerido para generar los probes"
    exit 77
fi

WORK="$(mktemp -d /tmp/nrld-e2e.XXXXXX)" || exit 1
trap 'rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }

python3 "$SRCDIR/test/gen_probes.py" "$WORK" >/dev/null || fail "gen_probes.py fallo"

# --- 1. NEEDED resuelto dentro del sysroot (extralibfinder) -> rc=0
if ! "$NR" "$WORK/need_vdpau" >/dev/null 2>&1; then
    fail "1: need_vdpau (NEEDED libvdpau_trace.so.1 en subdir del sysroot) deberia correr rc=0"
fi
echo "ok 1: need_vdpau corre rc=0"

# --- 2. sweep: dos corridas dejan a lo sumo una copia <base>-nrld-*
rm -f "$WORK"/need_vdpau-nrld-* 2>/dev/null
"$NR" "$WORK/need_vdpau" >/dev/null 2>&1
"$NR" "$WORK/need_vdpau" >/dev/null 2>&1
copies=$(ls -A "$WORK"/need_vdpau-nrld-* 2>/dev/null | wc -l)
if [ "$copies" -gt 1 ]; then
    fail "2: tras dos corridas quedan $copies copias (sweep debe dejar <=1)"
fi
echo "ok 2: sweep deja <=1 copia ($copies)"

# --- 3. NEEDED ausente: default SILENCIOSO; NRLD_DEBUG=1 avisa [ADV];
#     strict falla limpio y reporta el sysroot incompleto
"$NR" "$WORK/need_missing" >"$WORK/def.log" 2>&1
if grep -q "Falta la libreria glibc" "$WORK/def.log"; then
    fail "3: default deberia estar silencioso (sin [ADV]) ante NEEDED ausente"
fi
if ! NRLD_DEBUG=1 "$NR" "$WORK/need_missing" >"$WORK/adv.log" 2>&1; then
    echo "nota: need_missing devuelve rc!=0 (el loader no resuelve la lib) — se evalua solo el aviso"
fi
grep -q "Falta la libreria glibc" "$WORK/adv.log" \
    || fail "3: NRLD_DEBUG=1 deberia avisar [ADV] por NEEDED ausente"
if NEONATOX_STRICT_SYSROOT=1 NRLD_DEBUG=1 "$NR" "$WORK/need_missing" >"$WORK/str.log" 2>&1; then
    fail "3: strict deberia fallar (exit 1) por NEEDED ausente"
fi
grep -q "Sysroot glibc incompleto" "$WORK/str.log" \
    || fail "3: strict deberia reportar el sysroot incompleto"
echo "ok 3: default silencioso; NRLD_DEBUG=1 avisa; strict rc!=0"

# --- 4. LD_PRELOAD del proxy es transparente bajo musl (guard ABI)
if ! LD_PRELOAD="$PROXY" /bin/true >/dev/null 2>&1; then
    fail "4: el proxy rompe un binario musl (/bin/true)"
fi
if ! LD_PRELOAD="$PROXY" /bin/sh -c 'exit 0' >/dev/null 2>&1; then
    fail "4: el proxy rompe un binario musl (/bin/sh)"
fi
echo "ok 4: proxy transparente bajo musl (/bin/true, /bin/sh)"

# --- 5. canal: por defecto nrld NO escribe nada (ni stdout ni stderr).
#     Regresion de Investigacion_05: las lineas [DEBUG]/[ADV] en stdout
#     se convertian en argumentos de ld via command substitution.
"$NR" "$WORK/need_vdpau" >"$WORK/ch.out" 2>"$WORK/ch.err"
if [ -s "$WORK/ch.out" ]; then
    fail "5: nrld por defecto debe dejar el stdout limpio del programa"
fi
if [ -s "$WORK/ch.err" ]; then
    fail "5: nrld por defecto no debe escribir diagnostico a stderr"
fi
# con NRLD_DEBUG=3 el diagnostico va a stderr, NUNCA a stdout
NRLD_DEBUG=3 "$NR" "$WORK/need_vdpau" >"$WORK/dbg.out" 2>"$WORK/dbg.err"
if ! grep -q "Starting RLDispatcher" "$WORK/dbg.err"; then
    fail "5: NRLD_DEBUG=3 deberia escribir el diagnostico a stderr"
fi
if grep -q "\[DEBUG\]\|\[ADV\]\|\[INFO\]" "$WORK/dbg.out"; then
    fail "5: el diagnostico NUNCA debe ir a stdout"
fi
echo "ok 5: default silencioso; con NRLD_DEBUG=3 el log va a stderr"

# --- 6. scrub musl: un hijo musl NO hereda LD_LIBRARY_PATH/LD_PRELOAD
#     glibc. Regresion del crash real glycin/bwrap (GTK->libglycin->bwrap
#     musl heredaba el LD_LIBRARY_PATH del sysroot -> "Error relocating
#     libcap.so.2: __isoc23_strtoul" -> exit 127 -> Gtk:ERROR -> abort).
#     exec_scrub (glibc) execve'a /bin/sh (musl) con esos LD_* en su envp:
#     el proxy del build (NEONATOX_PROXY) debe scrubearlos antes del exec.
NEONATOX_PROXY="$PROXY" "$NR" "$WORK/exec_scrub" >"$WORK/scrub.out" 2>"$WORK/scrub.err"
if [ "$(cat "$WORK/scrub.out")" != "L= P= FOO=bar" ]; then
    fail "6: el hijo musl heredo LD_* glibc: '$(cat "$WORK/scrub.out")'"
fi
echo "ok 6: hijo musl ejecuta limpio (sin LD_LIBRARY_PATH/LD_PRELOAD glibc)"

# --- 7. keep glibc (control): los hijos GLIBC conservan el env intacto
#     (exec_keep ejecuta env_dump con el envp heredado; FOO=bar debe
#     sobrevivir al paso por el execve interpuesto del proxy).
FOO=bar NEONATOX_PROXY="$PROXY" "$NR" "$WORK/exec_keep" "$WORK/env_dump" >"$WORK/keep.out" 2>&1
grep -q '^FOO=bar$' "$WORK/keep.out" \
    || fail "7: el hijo glibc deberia conservar FOO=bar (env passthrough)"
echo "ok 7: hijo glibc conserva el env (FOO=bar)"

# --- 8. limite interno de dirs extra: agotado -> aviso DURO + lib faltante
#     Regresion del bug real: resolve_lib_path devolvia 1 (guard "OK") sin
#     registrar el dir donde vivia la lib, porque g_extra_libdirs ya estaba
#     lleno. El loader en runtime no veia ese dir -> "cannot open shared
#     object file". Con el fix, el guard avisa ("g_extra_libdirs lleno") y
#     reporta la lib como faltante.
#     need_multi necesita 3 libs en 3 subdirs NO estandar del sysroot
#     (vdpau/, gvfs/, cairo/) -> 3 dirs extra distintos.
if [ -n "$NR_LIM2" ] && [ -x "$NR_LIM2" ]; then
    out=$(NEONATOX_STRICT_SYSROOT=1 NRLD_DEBUG=1 "$NR_LIM2" "$WORK/need_multi" 2>&1)
    rc=$?
    echo "$out" | grep -q "g_extra_libdirs lleno" \
        || fail "8: deberia avisar '[ERROR] g_extra_libdirs lleno' al agotar el limite"
    echo "$out" | grep -q "Falta la libreria glibc" \
        || fail "8: la lib cuyo dir no se registro debe reportarse como faltante"
    if echo "$out" | grep -q "Todas las NEEDED"; then
        fail "8: el guard NO debe decir OK con el limite de dirs extra alcanzado"
    fi
    if [ "$rc" -eq 0 ]; then
        fail "8: en modo estricto debe fallar (rc!=0) con el limite alcanzado"
    fi
    # Con el limite real (MAX_EXTRA_DIRS=64) los 3 dirs caben y la app corre.
    if ! "$NR" "$WORK/need_multi" >/dev/null 2>&1; then
        fail "8: con MAX_EXTRA_DIRS=64 need_multi deberia correr rc=0"
    fi
    echo "ok 8: limite agotado -> [ERROR] g_extra_libdirs lleno + lib faltante; con limite 64 corre rc=0"
else
    echo "SKIP 8: falta el nrld con MAX_EXTRA_DIRS=2 (4to argumento)"
fi

# --- 9. parser de /etc/nrld.conf: "key = value" con espacios.
#     Regresion real: el tokenizador por espacios no veia el '=' dentro del
#     token, asi que log_level = 3 (y library_path/proxy) se ignoraban en
#     silencio y solo funcionaba el token suelto "strict".
if [ -n "$NR_CONF" ] && [ -n "$CONF_PATH" ]; then
    printf 'log_level = 3\n' > "$CONF_PATH"
    out=$("$NR_CONF" "$WORK/need_vdpau" 2>&1)
    echo "$out" | grep -q "Starting RLDispatcher" \
        || fail "9: 'log_level = 3' (con espacios) deberia activar [DEBUG]"

    printf 'log_level = 0\n' > "$CONF_PATH"
    out=$("$NR_CONF" "$WORK/need_vdpau" 2>&1)
    if echo "$out" | grep -q "Starting RLDispatcher"; then
        fail "9: 'log_level = 0' deberia silenciar el diagnostico"
    fi

    printf 'strict\nlog_level = 2\n' > "$CONF_PATH"
    out=$("$NR_CONF" "$WORK/need_vdpau" 2>&1)
    echo "$out" | grep -q "Modo estricto activado" \
        || fail "9: 'strict' y 'log_level = 2' deberian aplicarse"

    rm -f "$CONF_PATH"
    echo "ok 9: conf acepta 'key = value' (log_level 3/0, strict)"
else
    echo "SKIP 9: falta nrld-conf (5to/6to argumento)"
fi

# --- 10. NEEDED con offset > 256 KB dentro de .dynstr.
#      Regresion real: get_needed_names cacheaba .dynstr en 256 KB; en
#      binarios grandes (Electron, .dynstr ~858 KB) TODOS los NEEDED caian
#      fuera y el guard decia "[OK]". need_far pone el unico NEEDED en
#      offset 0x40101 y pide una lib inexistente: debe reportarse.
#      Usa el nrld de sysroot fake (con un core ELF minimo) para que el caso
#      no dependa de que el sysroot real este poblado: aisla el parser.
if [ -n "$NR_NOSYS" ] && [ -n "$NOSYS_ROOT" ]; then
    NR_FAR="$NR_NOSYS"
    mkdir -p "$NOSYS_ROOT/usr/lib" || fail "10: no se pudo crear $NOSYS_ROOT/usr/lib"
    cp "$WORK/need_vdpau" "$NOSYS_ROOT/usr/lib/libc.so.6"
    cp "$WORK/need_vdpau" "$NOSYS_ROOT/usr/lib/ld-linux-x86-64.so.2"
else
    NR_FAR="$NR"
fi
out=$(NEONATOX_STRICT_SYSROOT=1 NRLD_DEBUG=1 "$NR_FAR" "$WORK/need_far" 2>&1)
rc=$?
echo "$out" | grep -q "libnrld-missing-far.so.1" \
    || fail "10: el guard deberia parsear NEEDED mas alla de 256 KB de .dynstr"
echo "$out" | grep -q "Falta la libreria glibc" \
    || fail "10: need_far deberia reportarse como libreria faltante"
if echo "$out" | grep -q "Todas las NEEDED"; then
    fail "10: el guard NO debe decir OK cuando el NEEDED no se resuelve"
fi
if [ "$rc" -eq 0 ]; then
    fail "10: strict deberia fallar (rc!=0) con need_far"
fi
if [ -n "$NR_NOSYS" ] && [ -n "$NOSYS_ROOT" ]; then
    rm -f "$NOSYS_ROOT/usr/lib/libc.so.6" \
          "$NOSYS_ROOT/usr/lib/ld-linux-x86-64.so.2"
fi
echo "ok 10: NEEDED con offset >256 KB detectado (sin falso [OK])"

# --- 11. sysroot que NO es glibc: error claro antes de cualquier exec.
#      Regresion real: sin loader glibc se intentaba la copia con PT_INTERP
#      y el fallback, ambos ENOENT ("execve falló con código 2"). Ahora debe
#      avisar que el sysroot parece musl y salir sin execve.
if [ -n "$NR_NOSYS" ] && [ -n "$NOSYS_ROOT" ]; then
    mkdir -p "$NOSYS_ROOT/usr/lib" || fail "11: no se pudo crear $NOSYS_ROOT/usr/lib"
    : > "$NOSYS_ROOT/usr/lib/ld-musl-x86_64.so.1"
    out=$("$NR_NOSYS" "$WORK/need_vdpau" 2>&1)
    rc=$?
    echo "$out" | grep -q "El sysroot no es glibc" \
        || fail "11: deberia avisar que el sysroot no es glibc"
    echo "$out" | grep -q "falta el loader glibc" \
        || fail "11: deberia nombrar el loader glibc que falta"
    echo "$out" | grep -q "encontrado loader musl" \
        || fail "11: deberia detectar la firma musl del sysroot"
    if echo "$out" | grep -q "execve"; then
        fail "11: NO deberia intentar execve con el sysroot roto"
    fi
    if [ "$rc" -eq 0 ]; then
        fail "11: deberia fallar (rc!=0) con el sysroot no-glibc"
    fi
    echo "ok 11: sysroot no-glibc -> error claro, sin execve"
else
    echo "SKIP 11: falta nrld-nosys (7mo/8vo argumento)"
fi

echo "TODOS LOS TESTS OK"
exit 0