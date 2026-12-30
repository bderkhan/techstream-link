#!/bin/bash
# Runs our J2534 code on the Mac Studio through the real OpenPort 2.0 driver, against that project's simulated cable.
# Proves the calls into the library and the memory layout. It does not prove a real cable or a car.
# The driver and libusb are built from source in a folder of their own; nothing is installed.
set -euo pipefail
R=/Users/bderkhanstudio/Developer/Mac/projects/techstream-dongle
O=/Users/bderkhanstudio/Developer/Mac/projects/techstream-dongle-openport
DRIVER=343fc1b56691c7a28d098c065386459676ab68a0   # github.com/bisak/openport-j2534, 2026-11-13
ios-queue acquire --project techstream-dongle --owner techstream-dongle --task build --wait 600 --ttl 1200 >/dev/null
trap 'ios-queue release --owner techstream-dongle >/dev/null' EXIT
ios-mac-ssh "set -e
mkdir -p $O && cd $O
if [ ! -f driver/libj2534.dylib ]; then
  rm -rf driver libusb libusb.tar.bz2
  curl -fsSL -o libusb.tar.bz2 https://github.com/libusb/libusb/releases/download/v1.0.27/libusb-1.0.27.tar.bz2
  echo 'ffaa41d741a8a3bee244ac8e54a72ea05bf2879663c098c82fc5757853441575  libusb.tar.bz2' | shasum -a 256 -c - >/dev/null
  mkdir libusb && tar xjf libusb.tar.bz2 -C libusb --strip-components 1
  (cd libusb && ./configure --disable-shared --prefix=$O/usb && make -j4 install) >libusb.log 2>&1
  git clone -q https://github.com/bisak/openport-j2534.git driver
  (cd driver && git checkout -q $DRIVER && make PKG_CONFIG=true LIBUSB_CFLAGS=-I$O/usb/include/libusb-1.0 LIBUSB_LIBS='$O/usb/lib/libusb-1.0.a -framework Security' libj2534.dylib) >driver.log 2>&1 || { tail -20 driver.log; exit 1; }
fi
rm -f cable
python3 -I driver/tests/sim/openport_sim.py --ecu-model $R/scripts/openport-ecu.py:ECU --pty-file cable --log cable.log >/dev/null 2>&1 &
cable=\$!
trap 'kill \$cable' EXIT
for i in 1 2 3 4 5 6 7 8 9 10; do [ -s cable ] && break; sleep 0.3; done
cd $R
J2534_LIBRARY=$O/driver/libj2534.dylib OPENPORT_DEVICE=\$(cat $O/cable) swift test --filter testRealDriverOnSimulatedCable 2>&1"
