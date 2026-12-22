TARGET := iphone:clang:latest:16.0
ARCHS := arm64

TWEAK_NAME = LCPlus

LCPlus_FILES = LCPlus.m LCAppMetadata.m LCAppLaunch.m Grid/LGSourceManager.m Grid/LGSourceDetail.m Grid/LGInstallSupport.m
LCPlus_CFLAGS = -fobjc-arc -fblocks -O3 -fvisibility=hidden
LCPlus_FRAMEWORKS = Foundation UIKit CoreGraphics QuartzCore AVKit AVFoundation PhotosUI LocalAuthentication CoreHaptics ImageIO

.PHONY: all clean

all:
	@./build.sh

clean:
	@rm -f LCPlus.dylib LCPlus_*.deb LCPlus.zip LCPlus.plist
