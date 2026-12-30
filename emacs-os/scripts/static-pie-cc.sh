#!/bin/sh
# Linker for aarch64-unknown-linux-musl. Rust before 1.102 links static programs for it at a fixed
# address, though its libraries are position independent; ask for a random address, as on x86_64.
# With a newer Rust nothing here matches and this only calls cc.
for arg do
  shift
  case $arg in
    -static) arg=-static-pie ;;
    -no-pie) continue ;;
    */crt1.o) arg=${arg%crt1.o}rcrt1.o ;;
    */crtbegin.o) arg=${arg%.o}S.o ;;
    */crtend.o) arg=${arg%.o}S.o ;;
  esac
  set -- "$@" "$arg"
done
exec cc "$@"
