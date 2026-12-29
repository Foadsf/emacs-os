#!/bin/sh
# Run the Linux file on other systems, each without anything installed: linux_distros.sh EXE [IMAGE...]
# It must need nothing but the kernel.  Checks the service, Emacs with the shell, and the terminal version.
exe=$(readlink -f "$1"); shift
[ $# -gt 0 ] || set -- ubuntu:22.04 ubuntu:24.04 debian:12 debian:13 fedora:latest almalinux:9 opensuse/leap:15.6 archlinux:latest alpine:latest
bad=0
for image; do
    # Arch has no image for ARM.
    docker pull -q "$image" >/dev/null 2>&1 || { echo "SKIP  $image (no image for $(uname -m))"; continue; }
    out=$(docker run --rm -v "$exe:/exe:ro" "$image" sh -c '
        mkdir /w && cp /exe /w/emacs-os && cd /w && export EMACS_OS_DATA=/w/data TERM=xterm-256color
        ./emacs-os --selftest || exit 1
        ./emacs-os -Q --batch --eval "(progn (require (quote emacs-os-boot)) (emacs-os-start)
            (princ (format \"SHELL %s gnutls=%s sqlite=%s png=%s jpeg=%s svg=%s host=%s\n\" (buffer-name) (and (gnutls-available-p) t)
              (sqlite-available-p) (image-type-available-p (quote png)) (image-type-available-p (quote jpeg)) (image-type-available-p (quote svg))
              (and (network-lookup-address-info \"localhost\") t))) (emacs-os-daemon-stop))"' 2>&1)
    if echo "$out" | grep -q '^SHELL \*Emacs OS Home\* gnutls=t sqlite=t png=t jpeg=t svg=t host=t'; then
        echo "OK    $image"
    else
        bad=1; echo "FAIL  $image"; echo "$out" | tail -4 | sed 's/^/        /'
    fi
done
exit $bad