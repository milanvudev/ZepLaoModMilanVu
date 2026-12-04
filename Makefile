TARGET := iphone:clang:latest:14.0
# arm64 only: rust/zxpcm chỉ build được slice arm64 (Rust chưa có target arm64e);
# slice arm64 load bình thường trên máy arm64e.
ARCHS = arm64
INSTALL_TARGET_PROCESSES = Zalo

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ZaloXposediOS

ZaloXposediOS_FILES = Tweak.m ZXConfig.m ZXLog.m ZXHookEngine.m ZXAntiRecall.m ZXNetwork.m ZXScanner.m ZXUI.m ZXRecallMarker.m ZXBubble.m ZXBubbleIcon.m ZXCallRecorder.m
ZaloXposediOS_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
ZaloXposediOS_FRAMEWORKS = UIKit Foundation AudioToolbox AVFoundation CallKit
# rust/zxpcm -> libzxpcm.a (cargo build --release --target aarch64-apple-ios)
ZaloXposediOS_LDFLAGS = -L$(CURDIR)/rust/target/aarch64-apple-ios/release -lzxpcm

include $(THEOS_MAKE_PATH)/tweak.mk
