# 版本单一真相源：control 的 Version 字段。
# 编译期以 -DPT_VERSION 注入，源码里不再写死版本号（ptVer、设置页显示
# 都读这个宏）。改版本只改 control，别的地方不跟手改。
PT_VERSION := $(shell awk '/^Version:/{print $$2; exit}' $(CURDIR)/control)
export PT_VERSION

TARGET := iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME := roothide
FINALPACKAGE = 1
ARCHS = arm64 arm64e

SUBPROJECTS += PTSilentCallTweak Preferences

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/aggregate.mk

# 设置入口：系统设置 → PTSilentCall
before-package::
	mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"
	cp -f layout/Library/PreferenceLoader/Preferences/PTSilentCall.plist \
	      "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/PTSilentCall.plist"
