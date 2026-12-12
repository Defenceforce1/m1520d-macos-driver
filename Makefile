DEPS ?= .deps
TARGET ?= 27.2
CC = xcrun clang
CFLAGS = -std=c11 -O2 -Wall -Wextra -Werror -arch arm64 -mmacosx-version-min=$(TARGET)
# Do not ship absolute archive and source paths in the Mach-O debug map.
HELPER_LDFLAGS = -Wl,-S
build/m1520d-release build/m1520d-airprint-qa build/test-ipp-server: CFLAGS += -Wl,-dead_strip,-x
PAPPL = $(DEPS)/pappl
USB = $(DEPS)/libusb-1.0.30
LIBRARIES = $(PAPPL)/pappl/libpappl.a $(USB)/libusb/.libs/libusb-1.0.a
USB_STATUS = src/usb-status.c src/printer-status.c
USB_STATUS_HEADERS = src/airprint-policy.h src/usb.h src/printer-status.h
SCAN_STATUS = src/printer-status.c src/scan/CaptureResult.h $(USB_STATUS_HEADERS) $(PAPPL)/pappl/pappl.h
USB_LIBRARY = $(USB)/libusb/.libs/libusb-1.0.a
USB_FRAMEWORKS = -framework CoreFoundation -framework IOKit -framework Security
ENCODER = src/lhpl.c src/tone.c src/raster.c vendor/jbig/jbig85.c vendor/jbig/jbig_ar.c
ENCODER_HEADERS = src/lhpl.h src/tone.h src/raster.h
SOURCES = src/main.c src/airprint-policy.c src/usb.c $(USB_STATUS) $(ENCODER)
FRAMEWORKS = -framework AppKit -framework CoreFoundation -framework SystemConfiguration \
             -framework IOKit -framework Security

.PHONY: all deps test test-status
all: release

.PHONY: check
check: test test-status test-scan-export test-scan-native test-ipp-recovery test-release test-airprint-package

deps:
	MACOSX_DEPLOYMENT_TARGET=$(TARGET) ./scripts/build-deps.sh '$(DEPS)'

build/m1520d-airprint-qa build/test-ipp-server: CFLAGS += -DAIRPRINT_NAME='"M1520D AirPrint Candidate"'
build/m1520d-release: CFLAGS += -DAIRPRINT_NAME='"Lenovo M1520D"'
build/m1520d-release build/m1520d-airprint-qa: $(SOURCES) $(ENCODER_HEADERS) $(USB_STATUS_HEADERS) $(LIBRARIES) Makefile
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' -Ivendor/jbig $(SOURCES) \
	    $(foreach library,$(LIBRARIES),'$(library)') -lcups -lpam -lz $(FRAMEWORKS) $(HELPER_LDFLAGS) -o $@

build/m1520d-device-info: src/device-info.c src/maintenance.c src/maintenance.h $(USB_STATUS) $(USB_STATUS_HEADERS) $(USB_LIBRARY) $(PAPPL)/pappl/libpappl.a Makefile
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' $(filter %.c,$^) \
	    '$(USB_LIBRARY)' -lcups $(USB_FRAMEWORKS) $(HELPER_LDFLAGS) -o $@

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

build/m1520d-capture: src/scan/capture.c $(SCAN_STATUS) $(USB_LIBRARY) Makefile
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' $< src/printer-status.c -lcups '$(USB_LIBRARY)' $(USB_FRAMEWORKS) $(HELPER_LDFLAGS) -o $@

ICA_APP = build/M1520D-Scanner.app

.PHONY: ica
ica: $(ICA_APP)/Contents/_CodeSignature/CodeResources

build/m1520d-ica.o: src/scan/ica/Scanner.m src/scan/CaptureResult.h
	mkdir -p build
	$(CC) $(CFLAGS) -fobjc-arc -c $< -o $@

$(ICA_APP)/Contents/_CodeSignature/CodeResources: build/m1520d-ica.o build/m1520d-capture src/scan/ScanRaster.swift src/scan/ica/CaptureBridge.swift src/scan/ica/Info.plist src/scan/ica/DeviceMatchingInfo.plist
	mkdir -p '$(ICA_APP)/Contents/MacOS' '$(ICA_APP)/Contents/Resources'
	xcrun swiftc -swift-version 5 -module-cache-path build/swift-module-cache -O \
	    -target arm64-apple-macosx$(TARGET) $(filter %.swift %.o,$^) \
	    -framework ICADevices -o '$(ICA_APP)/Contents/MacOS/M1520DScanner'
	install -m 755 build/m1520d-capture '$(ICA_APP)/Contents/MacOS/m1520d-capture'
	install -m 644 src/scan/ica/Info.plist '$(ICA_APP)/Contents/Info.plist'
	install -m 644 src/scan/ica/DeviceMatchingInfo.plist '$(ICA_APP)/Contents/Resources/DeviceMatchingInfo.plist'
	/usr/bin/codesign --force --sign - '$(ICA_APP)'

SETTINGS_SOURCES = src/settings/PrintSettings.swift src/settings/SettingsApp.swift \
                   src/settings/DriverSession.swift \
                   src/settings/CopyJob.swift src/settings/CopyView.swift \
                   src/settings/DeviceInfoView.swift src/settings/PrintJobView.swift src/settings/PrintBlankPages.swift \
                   src/settings/MultiPageScan.swift \
                   src/settings/MultiPageScanView.swift src/scan/ScanRaster.swift
SETTINGS_TONE = build/settings-tone.o

$(SETTINGS_TONE): src/tone.c src/tone.h
	mkdir -p build
	$(CC) $(CFLAGS) -c src/tone.c -o $@

.PHONY: test-scan-native
test-scan-native: build/test-scan-ica build/test-scan-reconnect build/test-scan-capture build/test-capture-transport
	./build/test-scan-ica
	./build/test-scan-reconnect
	./build/test-scan-capture --transport-fixture

# Deliberately link only the mock libusb entry points, never the USB library.
build/test-capture-transport: tests/mock_scan_transport.c src/scan/capture.c $(SCAN_STATUS) $(USB)/libusb/libusb.h Makefile
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' $< src/printer-status.c -lcups -o $@

build/test-scan-ica: tests/test_scan_ica.m src/scan/ica/Scanner.m src/scan/CaptureResult.h
	mkdir -p build
	$(CC) $(CFLAGS) -fobjc-arc $< -framework Foundation -framework CoreGraphics -framework ImageIO \
	    -framework ICADevices -o $@

build/test-scan-reconnect: tests/test_scan_reconnect.c src/scan/capture.c $(SCAN_STATUS) $(USB)/libusb/libusb.h Makefile
	mkdir -p build
	$(CC) $(CFLAGS) -I'$(PAPPL)' -I'$(USB)/libusb' $< src/printer-status.c -lcups -o $@

build/test-scan-capture: tests/test_scan_capture.swift src/scan/ScanRaster.swift
	mkdir -p build
	xcrun swiftc -swift-version 5 -module-cache-path build/swift-module-cache -O \
	    -target arm64-apple-macosx$(TARGET) $^ -o $@

.PHONY: test-scan-export
test-scan-export: build/test-scan-export
	./build/test-scan-export

build/test-scan-export: tests/test_scan_export.swift src/scan/ScanRaster.swift src/settings/MultiPageScan.swift
	mkdir -p build
	xcrun swiftc -swift-version 5 -module-cache-path build/swift-module-cache -O \
	    -target arm64-apple-macosx$(TARGET) $^ -o $@
.PHONY: test-ipp-recovery
test-ipp-recovery: build/test-ipp-server build/test-ipp-raster build/test-ipp-native-client
	python3 tests/test_ipp_recovery.py

build/test-ipp-server: tests/ipp_mock_main.c tests/fake_libusb.c $(SOURCES) $(ENCODER_HEADERS) $(USB_STATUS_HEADERS) $(LIBRARIES) Makefile
	mkdir -p build
	$(CC) $(CFLAGS) -DM1520D_POLICY_TEST -Isrc -I'$(PAPPL)' -I'$(USB)/libusb' -Ivendor/jbig \
	    tests/ipp_mock_main.c tests/fake_libusb.c $(filter-out src/main.c,$(SOURCES)) \
	    '$(PAPPL)/pappl/libpappl.a' \
	    -lcups -lpam -lz $(FRAMEWORKS) -o $@

build/test-ipp-raster: tests/ipp_raster_fixture.c
	mkdir -p build
	$(CC) $(CFLAGS) $< -lcups -o $@

build/test-ipp-native-client: tests/ipp_native_client.c
	mkdir -p build
	$(CC) $(CFLAGS) $< -lcups -o $@

build/release-settings build/airprint-qa-settings: $(SETTINGS_SOURCES) $(SETTINGS_TONE) src/settings/module.modulemap Makefile
	mkdir -p build
	xcrun swiftc -swift-version 5 $(if $(filter build/airprint-qa-settings,$@),-D AIRPRINT_QA) -module-cache-path build/swift-module-cache -O \
	    -target arm64-apple-macosx$(TARGET) -I src/settings $(SETTINGS_SOURCES) $(SETTINGS_TONE) -o $@

build/airprint-qa-scan: tests/airprint_qa_scan.m
	mkdir -p build
	$(CC) $(CFLAGS) -fobjc-arc $< -framework Foundation -framework ImageCaptureCore \
	    -framework ImageIO -framework CoreGraphics -o $@

.PHONY: test-airprint-package
test-airprint-package: airprint-qa build/test-ipp-server build/airprint-qa-scan
	./build/airprint-qa-scan --self-test
	python3 tests/test_airprint_package.py

.PHONY: release test-release
settings settings-native: release
.PHONY: settings settings-native airprint-qa
APP_INPUTS = $(ICA_APP)/Contents/_CodeSignature/CodeResources build/m1520d-device-info \
             src/settings/Info.plist src/settings/InfoPlist.strings scripts/assemble.py \
             scripts/airprint-install.sh.in scripts/airprint.sh.in scripts/airprint-migrate.sh

release: $(APP_INPUTS) build/release-settings build/m1520d-release
	python3 scripts/assemble.py release

airprint-qa: $(APP_INPUTS) build/airprint-qa-settings build/m1520d-airprint-qa
	python3 scripts/assemble.py airprint-qa


test-release: release build/test-print-defaults
	./build/test-print-defaults
	python3 tests/test_airprint_upgrade.py
	python3 tests/test_airprint_cleanup.py

build/test-print-defaults: tests/test_print_defaults.swift $(SETTINGS_SOURCES) $(SETTINGS_TONE) src/settings/module.modulemap Makefile
	mkdir -p build
	xcrun swiftc -swift-version 5 -D PRINT_MODEL_TEST -module-cache-path build/swift-module-cache \
	    -target arm64-apple-macosx$(TARGET) -I src/settings $(SETTINGS_SOURCES) $(SETTINGS_TONE) $< -o $@
