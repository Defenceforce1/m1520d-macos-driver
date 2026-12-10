DEPS ?= .deps
TARGET ?= 27.2
CC = xcrun clang
CFLAGS = -std=c11 -O2 -Wall -Wextra -Werror -arch arm64 -mmacosx-version-min=$(TARGET)
PAPPL = $(DEPS)/pappl
USB = $(DEPS)/libusb-1.0.30
SSL = $(DEPS)/openssl-3.5.10
LIBRARIES = $(PAPPL)/pappl/libpappl.a $(USB)/libusb/.libs/libusb-1.0.a $(SSL)/libssl.a $(SSL)/libcrypto.a
USB_STATUS = src/usb-status.c src/printer-status.c
USB_STATUS_HEADERS = src/usb.h src/printer-status.h
USB_LIBRARY = $(USB)/libusb/.libs/libusb-1.0.a
USB_FRAMEWORKS = -framework CoreFoundation -framework IOKit -framework Security
SOURCES = src/main.c src/lhpl.c src/tone.c src/usb.c $(USB_STATUS) vendor/jbig/jbig85.c vendor/jbig/jbig_ar.c
FRAMEWORKS = -framework AppKit -framework CoreFoundation -framework SystemConfiguration \
             -framework IOKit -framework Security

.PHONY: all deps test test-status
all: build/m1520d-printer build/m1520d-device-info

deps:
	MACOSX_DEPLOYMENT_TARGET=$(TARGET) ./scripts/build-deps.sh '$(DEPS)'

build/m1520d-printer: $(SOURCES) src/lhpl.h src/tone.h $(USB_STATUS_HEADERS) $(LIBRARIES)
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' -Ivendor/jbig $(SOURCES) \
	    $(foreach library,$(LIBRARIES),'$(library)') -lcups -lpam -lz $(FRAMEWORKS) -o $@

build/m1520d-device-info: src/device-info.c src/maintenance.c src/maintenance.h $(USB_STATUS) $(USB_STATUS_HEADERS) $(USB_LIBRARY) $(PAPPL)/pappl/libpappl.a
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' $(filter %.c,$^) \
	    '$(USB_LIBRARY)' -lcups $(USB_FRAMEWORKS) -o $@

build/test-lhpl: tests/test_lhpl.c src/lhpl.c vendor/jbig/jbig85.c vendor/jbig/jbig_ar.c
	mkdir -p build
	$(CC) $(CFLAGS) -Isrc -Ivendor/jbig $^ -o $@

build/test-tone: tests/test_tone.c src/tone.c src/tone.h
	mkdir -p build
	$(CC) $(CFLAGS) -Isrc $(filter %.c,$^) -o $@

test: build/test-lhpl build/test-tone
	./build/test-lhpl
	./build/test-tone

build/test-printer-status: tests/test_printer_status.c src/printer-status.c src/printer-status.h
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -Isrc $(filter %.c,$^) -lcups -o $@

build/test-maintenance: tests/test_maintenance.c src/maintenance.c src/maintenance.h $(USB_STATUS_HEADERS)
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' -Isrc $(filter %.c,$^) -o $@

test-status: build/test-printer-status build/test-maintenance
	./build/test-printer-status
	./build/test-maintenance

.PHONY: scan
scan: build/m1520d-capture build/m1520d-scan-service

build/m1520d-capture: src/scan/capture.c $(USB_LIBRARY)
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(USB)/libusb' $< '$(USB_LIBRARY)' $(USB_FRAMEWORKS) -o $@

build/m1520d-scan-service: src/scan/HTTPServer.swift src/scan/ScanRaster.swift src/scan/main.swift
	mkdir -p build
	xcrun swiftc -swift-version 5 -module-cache-path build/swift-module-cache -O \
	    -target arm64-apple-macosx$(TARGET) $^ -o $@

SETTINGS_APP = build/M1520D-Settings.app
SETTINGS_SOURCES = src/settings/PrintSettings.swift src/settings/SettingsApp.swift \
                   src/settings/DeviceInfoView.swift src/settings/PrintJobView.swift src/settings/PrintBlankPages.swift \
                   src/settings/MultiPageScan.swift \
                   src/settings/MultiPageScanView.swift src/scan/ScanRaster.swift
SETTINGS_TONE = build/settings-tone.o

.PHONY: settings
settings: $(SETTINGS_APP)/Contents/_CodeSignature/CodeResources

$(SETTINGS_TONE): src/tone.c src/tone.h
	mkdir -p build
	$(CC) $(CFLAGS) -c src/tone.c -o $@

$(SETTINGS_APP)/Contents/_CodeSignature/CodeResources: $(SETTINGS_SOURCES) $(SETTINGS_TONE) src/settings/module.modulemap src/settings/Info.plist scripts/setup.sh build/m1520d-capture build/m1520d-device-info
	mkdir -p '$(SETTINGS_APP)/Contents/MacOS' '$(SETTINGS_APP)/Contents/Resources' '$(SETTINGS_APP)/Contents/Helpers'
	xcrun swiftc -swift-version 5 -module-cache-path build/swift-module-cache -O \
	    -target arm64-apple-macosx$(TARGET) -I src/settings $(SETTINGS_SOURCES) $(SETTINGS_TONE) \
	    -o '$(SETTINGS_APP)/Contents/MacOS/M1520DSettings'
	install -m 644 src/settings/Info.plist '$(SETTINGS_APP)/Contents/Info.plist'
	install -m 755 scripts/setup.sh '$(SETTINGS_APP)/Contents/Resources/setup.sh'
	install -m 755 build/m1520d-capture '$(SETTINGS_APP)/Contents/Helpers/m1520d-capture'
	install -m 755 build/m1520d-device-info '$(SETTINGS_APP)/Contents/Helpers/m1520d-device-info'
	/usr/bin/codesign --force --sign - '$(SETTINGS_APP)'
