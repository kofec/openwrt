#!/bin/sh
# resize_rootfs.sh - rozciaga partycje rootfs na cala karte (OpenWrt z karty SD/USB)
#
# Obrazy sa robione pod najmniejsza karte: WeTek Play (meson) i Raspberry Pi 1
# pod 512 MB (CONFIG_TARGET_ROOTFS_PARTSIZE=384), Raspberry Pi 4 pod 1 GB (512).
# Na wiekszej karcie reszta miejsca lezy odlogiem. Ten skrypt:
#   1. rozciaga p2 (squashfs + nakladka) w tablicy MBR do konca karty,
#   2. robi kopie konfiguracji (sysupgrade -k -b) na partycje FAT jako
#      sysupgrade.tgz - przy starcie zabiera ja 79_move_config, a 80_mount_root
#      rozpakowuje, tak samo jak po sysupgrade,
#   3. stawia znacznik jffs2mark (0xdeadc0de na poczatku nakladki): mount_root
#      przy nastepnym starcie formatuje f2fs od nowa, juz na calej partycji,
#   4. restartuje.
#
# Nakladka powstaje od nowa: wraca tylko to, co obejmuje kopia sysupgrade
# (/etc/config, /etc/sysupgrade.conf, np. /root/). Pakiety doinstalowane po
# wgraniu obrazu i dane spoza listy (np. /overlay/docker) przepadaja - lista
# pakietow zostaje w /etc/backup/installed_packages.txt. Najlepiej uruchomic
# zaraz po pierwszym starcie z nowo wgranej karty.
#
# Sysupgrade na rozciagnietej karcie widzi inny uklad partycji i zapisuje cala
# karte (p2 wraca do rozmiaru z obrazu, konfiguracja zostaje) - wtedy uruchomic
# ponownie.
#
# W obrazie jako /usr/sbin/resize_rootfs.sh (base-files celow meson i bcm27xx
# w forku kofec/openwrt); zrodlo: MojeRepo openwrt/resize_rootfs.sh.
#
# Uzycie (na urzadzeniu, jako root):
#   resize_rootfs.sh -n     # tylko pokaz, co by zrobil
#   resize_rootfs.sh        # zrob, z pytaniem przed zapisem
#   resize_rootfs.sh -y     # zrob bez pytania
#
# Wymaga: busybox (dd, hexdump, printf), fstools (jffs2mark), sysupgrade.
# Nie zna GPT ani partycji za rootfs - wtedy konczy sie bez zmian.

DRY=0
YES=0

blad() { echo "BLAD: $*" >&2; exit 1; }
info() { echo "$*"; }

uzycie() {
	awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
	exit "${1:-0}"
}

while getopts nyh o; do
	case "$o" in
	n) DRY=1 ;;
	y) YES=1 ;;
	h) uzycie 0 ;;
	*) uzycie 1 ;;
	esac
done

[ "$(id -u)" = 0 ] || blad "uruchom jako root"
for k in dd hexdump printf jffs2mark sysupgrade; do
	command -v "$k" >/dev/null 2>&1 || blad "brak polecenia $k"
done

# --- skad system wstaje: loop nakladki -> partycja ze squashfs -> dysk -------

LOOP= PART= OFF=
for l in /sys/block/loop*; do
	[ -r "$l/loop/backing_file" ] || continue
	o=$(cat "$l/loop/offset" 2>/dev/null)
	[ -n "$o" ] && [ "$o" -gt 0 ] || continue
	p=$(basename "$(cat "$l/loop/backing_file")")
	[ -r "/sys/class/block/$p/partition" ] || continue
	[ "$(dd if="/dev/$p" bs=4 count=1 2>/dev/null)" = "hsqs" ] || continue
	LOOP=${l##*/}; PART=$p; OFF=$o
	break
done
[ -n "$PART" ] || blad "nie znalazlem nakladki na loop za squashfs (to nie obraz z karty SD?)"
grep -q "^/dev/$LOOP /overlay " /proc/mounts \
	|| grep -q " /overlay f2fs " /proc/mounts \
	|| blad "/overlay nie jest zamontowane z /dev/$LOOP"

DISK=$(basename "$(readlink -f "/sys/class/block/$PART/..")")
[ -b "/dev/$DISK" ] || blad "nie ustalilem dysku dla $PART"
[ "$(cat "/sys/block/$DISK/queue/logical_block_size")" = 512 ] \
	|| blad "$DISK: sektor inny niz 512 B"

PNUM=$(cat "/sys/class/block/$PART/partition")
START=$(cat "/sys/class/block/$PART/start")
SIZE=$(cat "/sys/class/block/$PART/size")
TOTAL=$(cat "/sys/block/$DISK/size")
[ "$PNUM" -ge 1 ] && [ "$PNUM" -le 4 ] || blad "$PART nie jest partycja podstawowa MBR"

FATP=
for s in /sys/block/"$DISK"/"$DISK"*; do
	[ -r "$s/partition" ] || continue
	n=$(cat "$s/partition"); st=$(cat "$s/start")
	[ "$n" = 1 ] && FATP=${s##*/}
	[ "$s" = "/sys/block/$DISK/$PART" ] && continue
	[ "$st" -gt "$START" ] && blad "za $PART lezy partycja ${s##*/} - nie ruszam"
done
[ -n "$FATP" ] && [ "$FATP" != "$PART" ] || blad "brak partycji FAT (p1) na $DISK"

# --- MBR ---------------------------------------------------------------------

rd8()  { hexdump -v -s "$1" -n 1 -e '1/1 "%02x"' "/dev/$DISK"; }
rd32() {	# little endian, niezaleznie od procesora
	set -- $(hexdump -v -s "$1" -n 4 -e '4/1 "%u "' "/dev/$DISK")
	echo $(( $1 + ($2 << 8) + ($3 << 16) + ($4 << 24) ))
}
wr32() {
	local v=$2 s= i
	for i in 0 1 2 3; do
		s="$s\\$(printf %03o $((v & 255)))"
		v=$((v >> 8))
	done
	printf "$s" | dd of="/dev/$DISK" bs=1 seek="$1" count=4 conv=notrunc,fsync 2>/dev/null
}

[ "$(rd8 510)$(rd8 511)" = "55aa" ] || blad "$DISK: brak sygnatury MBR"
for i in 0 1 2 3; do
	[ "$(rd8 $((446 + 16 * i + 4)))" = "ee" ] && blad "$DISK: tablica GPT - nieobslugiwana"
done
E=$((446 + 16 * (PNUM - 1)))
[ "$(rd32 $((E + 8)))" = "$START" ] || blad "MBR: poczatek p$PNUM nie zgadza sie z jadrem"
MBRSIZE=$(rd32 $((E + 12)))

# nowy rozmiar: do konca dysku, w pelnych MiB; MBR miesci najwyzej 2^32-1 sektorow
NEW=$(( (TOTAL - START) / 2048 * 2048 ))
[ "$NEW" -gt 4294967295 ] && NEW=$(( 4294967295 / 2048 * 2048 ))

MIB=$((1024 * 1024))
OVL_KB=$(df -k /overlay | awk 'NR==2 {print $2}')
OVL_USED_KB=$(df -k /overlay | awk 'NR==2 {print $3}')
LOOP_B=$(( SIZE * 512 - OFF ))
NEWLOOP_B=$(( NEW * 512 - OFF ))

GROW_PART=0
GROW_OVL=0
[ $((NEW - MBRSIZE)) -ge $((16 * 2048)) ] && GROW_PART=1
# nakladka mniejsza od loopa o > 64 MiB (f2fs zjada troche na metadane)
[ $((NEWLOOP_B / 1024 - OVL_KB)) -gt $((64 * 1024)) ] && GROW_OVL=1

info "Dysk:      /dev/$DISK, $((TOTAL / 2048)) MiB"
info "FAT:       /dev/$FATP"
info "Rootfs:    /dev/$PART (p$PNUM), start $((START / 2048)) MiB, $((SIZE / 2048)) MiB (w MBR $((MBRSIZE / 2048)) MiB)"
info "Squashfs:  $((OFF / MIB)) MiB, nakladka /dev/$LOOP f2fs: $((OVL_KB / 1024)) MiB, zajete $((OVL_USED_KB / 1024)) MiB"
info "Po zmianie: p$PNUM $((NEW / 2048)) MiB, nakladka ok. $((NEWLOOP_B / MIB)) MiB"

if [ "$GROW_PART" = 0 ] && [ "$GROW_OVL" = 0 ]; then
	info "Nic do zrobienia: partycja i nakladka zajmuja juz cala karte."
	exit 0
fi

info ""
[ "$GROW_PART" = 1 ] && info "- zapis rozmiaru p$PNUM w MBR: $MBRSIZE -> $NEW sektorow"
info "- kopia konfiguracji (sysupgrade -k -b) na /dev/$FATP jako sysupgrade.tgz"
info "- jffs2mark: nakladka do sformatowania przy starcie, potem reboot"
info "  (pierwszy start formatuje f2fs - na duzej karcie kilka minut, nie wylaczac)"

if [ -d /overlay/docker ]; then
	d=$(du -sk /overlay/docker 2>/dev/null | awk '{print $1}')
	[ "${d:-0}" -gt 1024 ] && info "UWAGA: /overlay/docker ma $((d / 1024)) MiB - przepadnie"
fi
info "UWAGA: pakiety doinstalowane po wgraniu obrazu przepadna (lista w /etc/backup/installed_packages.txt)"

[ "$DRY" = 1 ] && { info "(-n: bez zmian)"; exit 0; }

if [ "$YES" != 1 ]; then
	printf '\nWpisz TAK, zeby kontynuowac: '
	read -r odp || odp=
	[ "$odp" = "TAK" ] || { info "Przerwane, bez zmian."; exit 1; }
fi

# --- FAT: kopia MBR i konfiguracji -------------------------------------------

FATMNT=$(awk -v d="/dev/$FATP" '$1 == d {print $2; exit}' /proc/mounts)
UMOUNT=0
if [ -z "$FATMNT" ]; then
	FATMNT=/tmp/resize_fat
	mkdir -p "$FATMNT"
	mount -t vfat -o rw,noatime "/dev/$FATP" "$FATMNT" || blad "nie montuje /dev/$FATP"
	UMOUNT=1
else
	mount -o remount,rw "$FATMNT" 2>/dev/null
fi
koniec_fat() { sync; [ "$UMOUNT" = 1 ] && umount "$FATMNT"; }

# kopia MBR tylko przed jego zmiana i bez nadpisywania starszej (ponowne
# uruchomienie po przerwanym biegu zapisaloby juz zmieniony MBR)
if [ "$GROW_PART" = 1 ] && [ ! -e "$FATMNT/mbr_przed_resize.bin" ]; then
	dd if="/dev/$DISK" of="$FATMNT/mbr_przed_resize.bin" bs=512 count=1 2>/dev/null \
		|| { koniec_fat; blad "kopia MBR na FAT nieudana"; }
fi

rm -f /tmp/resize_sysupgrade.tgz
sysupgrade -k -b /tmp/resize_sysupgrade.tgz >/dev/null \
	&& [ -s /tmp/resize_sysupgrade.tgz ] \
	|| { koniec_fat; blad "sysupgrade -b nieudane"; }
cp /tmp/resize_sysupgrade.tgz "$FATMNT/sysupgrade.tgz" \
	&& cmp -s /tmp/resize_sysupgrade.tgz "$FATMNT/sysupgrade.tgz" \
	|| { rm -f "$FATMNT/sysupgrade.tgz"; koniec_fat; blad "zapis sysupgrade.tgz na FAT nieudany"; }
info "Kopia: $FATMNT/sysupgrade.tgz ($(wc -c < /tmp/resize_sysupgrade.tgz) B)"
koniec_fat

# --- MBR -----------------------------------------------------------------------

if [ "$GROW_PART" = 1 ]; then
	wr32 $((E + 12)) "$NEW"
	sync
	[ "$(rd32 $((E + 12)))" = "$NEW" ] || blad "MBR po zapisie nie zgadza sie - NIE restartuj, przywroc mbr_przed_resize.bin"
	info "MBR: p$PNUM ma teraz $((NEW / 2048)) MiB"
fi

# --- nakladka do formatu i restart -----------------------------------------------

# bez -y factoryreset pyta "[N/y]" i bez terminala przyjmuje N
jffs2mark -y || blad "jffs2mark nieudany (MBR juz zmieniony; po restarcie nakladka zostanie stara)"
sync
m=$(hexdump -v -n 4 -e '4/1 "%02x"' "/dev/$LOOP")
[ "$m" = "deadc0de" ] || blad "brak znacznika deadc0de na /dev/$LOOP ($m)"

info "Restart. Po starcie: df -h /overlay"
[ "$YES" = 1 ] || sleep 3
reboot
