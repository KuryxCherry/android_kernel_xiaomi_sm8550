#!/system/bin/sh
# Resolve exact ELF file offsets for Surface::queueBuffer / Surface::dequeueBuffer
# from /system/lib64/libgui.so and configure /sys/kernel/kfas/probes.

LIB="/system/lib64/libgui.so"
KFAS_PROBES="/sys/kernel/kfas/probes"

[ -f "$LIB" ] || exit 1
[ -w "$KFAS_PROBES" ] || exit 1
LIB_SIZE=$(wc -c < "$LIB" 2>/dev/null | awk 'NF == 1 && $1 ~ /^[0-9]+$/ { print $1; exit }')
[ -n "$LIB_SIZE" ] || exit 1

# Compute file_offset = st_value - p_vaddr + p_offset using the executable PT_LOAD segment
resolve_sym_offset() {
    sym="$1"
    sym_info=$(readelf -Ws "$LIB" 2>/dev/null | awk -v s="$sym" '
        BEGIN {
            p = 1
            while (p * 2 > p && p * 2 + 1 != p * 2) p = p * 2
            max_safe = p + (p - 1)
        }
        function h2d(h,   i, c, n, d, lim) {
            h = tolower(h)
            sub(/^0x/, "", h)
            if (length(h) == 0 || h !~ /^[0-9a-f]+$/) return -1
            n = 0
            for (i = 1; i <= length(h); i++) {
                c = substr(h, i, 1)
                d = index("0123456789abcdef", c) - 1
                if (d < 0) return -1
                lim = int((max_safe - d) / 16)
                if (n > lim) return -1
                n = n * 16 + d
            }
            return n
        }
        function d2n(sval,   i, c, n, d, lim) {
            if (length(sval) == 0 || sval !~ /^[0-9]+$/) return -1
            n = 0
            for (i = 1; i <= length(sval); i++) {
                c = substr(sval, i, 1)
                d = index("0123456789", c) - 1
                if (d < 0) return -1
                lim = int((max_safe - d) / 10)
                if (n > lim) return -1
                n = n * 10 + d
            }
            return n
        }
        function parse_size(sval) {
            if (sval ~ /^0[xX][0-9a-fA-F]+$/) return h2d(sval)
            return d2n(sval)
        }
        NF >= 8 && $8 == s && $4 == "FUNC" && $7 != "UND" && $7 ~ /^[0-9]+$/ && $7 + 0 > 0 {
            v = h2d($2)
            sz = parse_size($3)
            if (v > 0 && sz >= 0) {
                print $2, $3
                found = 1
                exit
            }
        }
        END { if (!found) exit 1 }
    ') || return 1
    [ -n "$sym_info" ] || return 1
    IFS=' ' read -r vaddr_hex sym_size <<EOF
$sym_info
EOF
    [ -n "$vaddr_hex" ] && [ -n "$sym_size" ] || return 1

    # Find matching executable PT_LOAD segment (p_vaddr <= vaddr < p_vaddr + p_filesz)
    readelf -lW "$LIB" 2>/dev/null | awk -v vh="$vaddr_hex" -v sz_raw="$sym_size" -v lib_sz="$LIB_SIZE" '
        function h2d(h,   i, c, n, d, lim) {
            h = tolower(h)
            sub(/^0x/, "", h)
            if (length(h) == 0 || h !~ /^[0-9a-f]+$/) return -1
            n = 0
            for (i = 1; i <= length(h); i++) {
                c = substr(h, i, 1)
                d = index("0123456789abcdef", c) - 1
                if (d < 0) return -1
                lim = int((max_safe - d) / 16)
                if (n > lim) return -1
                n = n * 16 + d
            }
            return n
        }
        function d2n(sval,   i, c, n, d, lim) {
            if (length(sval) == 0 || sval !~ /^[0-9]+$/) return -1
            n = 0
            for (i = 1; i <= length(sval); i++) {
                c = substr(sval, i, 1)
                d = index("0123456789", c) - 1
                if (d < 0) return -1
                lim = int((max_safe - d) / 10)
                if (n > lim) return -1
                n = n * 10 + d
            }
            return n
        }
        function parse_size(sval) {
            if (sval ~ /^0[xX][0-9a-fA-F]+$/) return h2d(sval)
            return d2n(sval)
        }
        BEGIN {
            p = 1
            while (p * 2 > p && p * 2 + 1 != p * 2) p = p * 2
            max_safe = p + (p - 1)
            fsz = d2n(lib_sz)
            v = h2d(vh)
            ssz = parse_size(sz_raw)
            if (fsz <= 0 || v <= 0 || ssz < 0) exit 1
        }
        $1 == "LOAD" {
            if (NF < 8) next
            has_e = 0
            bad_flg = 0
            for (i = 7; i < NF; i++) {
                if ($i !~ /^[RWE]+$/) bad_flg = 1
                if (index($i, "E") > 0) has_e = 1
            }
            if (bad_flg || !has_e) next
            poff = h2d($2)
            pvad = h2d($3)
            pfsz = h2d($5)
            if (poff < 0 || pvad < 0 || pfsz < 0) exit 1
            if (pfsz == 0) next
            if (v >= pvad && (v - pvad) < pfsz) {
                delta = v - pvad
                if (poff > max_safe - delta) exit 1
                foff = poff + delta
                if (foff < 0 || foff >= fsz) exit 1
                if (poff >= fsz || pfsz > fsz - poff) exit 1
                if (ssz > pfsz - delta) exit 1
                if (ssz > fsz - foff) exit 1
                printf "0x%x\n", foff
                found = 1
                exit
            }
        }
        END { if (!found) exit 1 }
    '
}

Q_OFF=""
for sym in \
    "_ZN7android7Surface16hook_queueBufferEP13ANativeWindowP19ANativeWindowBufferi" \
    "_ZN7android7Surface11queueBufferEP19ANativeWindowBufferi" \
    "_ZN7android7Surface11queueBufferEP19ANativeWindowBufferiPNS_24SurfaceQueueBufferOutputE" \
    "_ZN7android7Surface15queueBufferImplERKNS_2spINS_13GraphicBufferEEERKNS1_INS_5FenceEEEPKNS_23SurfaceQueueBufferInputEPNS_24SurfaceQueueBufferOutputE"; do
    if off=$(resolve_sym_offset "$sym") && [ -n "$off" ]; then
        Q_OFF="$off"
        break
    fi
done

DQ_OFF="-"
for sym in \
    "_ZN7android7Surface18hook_dequeueBufferEP13ANativeWindowPP19ANativeWindowBufferPi" \
    "_ZN7android7Surface13dequeueBufferEPNS_2spINS_13GraphicBufferEEEPi" \
    "_ZN7android7Surface13dequeueBufferEPP19ANativeWindowBufferPi"; do
    if off=$(resolve_sym_offset "$sym") && [ -n "$off" ]; then
        DQ_OFF="$off"
        break
    fi
done

[ -n "$Q_OFF" ] || exit 1
# probes_store tears down the current game even for an identical write.
# Manual maintenance must not disturb it. Boot/hot reload own their watcher.
if [ "$1" = manual ]; then
    if IFS= read -r current < "$KFAS_PROBES" && [ "$current" = "$LIB $Q_OFF $DQ_OFF" ]; then
        echo '探针已是最新，未重复写入'
        exit 0
    fi
    if ! read -r pid rest < "${KFAS_PROBES%/*}/target" || [ "$pid" != 0 ]; then
        echo '游戏会话正在运行或状态不可用，未更改探针，请退出游戏后重试' >&2
        exit 1
    fi
fi
if ! printf '%s %s %s\n' "$LIB" "$Q_OFF" "$DQ_OFF" > "$KFAS_PROBES"; then
    exit 1
fi
echo "kfas: configured probes -> $LIB queue=$Q_OFF dequeue=$DQ_OFF"
