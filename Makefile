TARGET_NAME = MT5RiskGuard
SDK_PATH    = $(shell xcrun --sdk iphoneos --show-sdk-path)
CC          = $(shell xcrun --sdk iphoneos --find clang)
MIN_IOS     = 15.0

CFLAGS = -arch arm64 \
         -isysroot $(SDK_PATH) \
         -miphoneos-version-min=$(MIN_IOS) \
         -fobjc-arc \
         -O2 \
         -Wall \
         -Wno-unused-function

LDFLAGS = -dynamiclib \
          -install_name @rpath/$(TARGET_NAME).dylib \
          -framework Foundation \
          -framework UIKit \
          -framework CoreGraphics \
          -framework QuartzCore

all: build/$(TARGET_NAME).dylib

build/$(TARGET_NAME).dylib: Tweak/MT5RiskGuard.m
	@mkdir -p build
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<
	codesign --force --sign - $@

clean:
	rm -rf build
