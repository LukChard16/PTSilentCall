TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME := roothide
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = PTSilentCall
PTSilentCall_FILES = RootListController.m
PTSilentCall_FRAMEWORKS = UIKit
PTSilentCall_PRIVATE_FRAMEWORKS = Preferences
PTSilentCall_INSTALL_PATH = /Library/PreferenceBundles
# -fobjc-arc 必须开：Theos 默认 MRC，specifiers 数组不 retain，iOS16 上点开
# 第一行就 SIGBUS（0.0.5 的崩溃日志：specifierAtIndex:）。
PTSilentCall_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-objc-method-access
# 与 Tweak 同一个版本宏，来源仍是 control
PTSilentCall_CFLAGS += -DPT_VERSION='"$(PT_VERSION)"'
PTSilentCall_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk
